// SPDX-License-Identifier: MIT
/*
 * CRT Beam Simulator - ReShade FX port for gamescope
 *
 * Ported from the Blur Busters CRT Beam Simulator (crt-simulator.glsl, MIT):
 *   https://github.com/blurbusters/crt-beam-simulator
 *   Copyright 2024 Mark Rejhon (@BlurBusters) & Timothy Lottes (@NOTimothyLottes)
 *
 * Changes from the reference, to make it a real-time gamescope filter rather
 * than a Shadertoy demo:
 *   - Translated GLSL -> ReShade FX. ReShade's texcoord origin is top-left, so
 *     the vertical scan-direction cases are flipped relative to the reference.
 *   - Real 3-cycle frame history. The reference fakes motion by horizontally
 *     shifting one texture; its comments recommend a "3 frame trailing buffer"
 *     for production. We capture the source frame into one of three persistent
 *     textures at each refresh-cycle boundary and read those back.
 *   - gamescope integration: auto refresh rate (gamescope_refresh_mhz) and a
 *     repaint every vblank (gamescope_always_paint) so the beam keeps sweeping
 *     on static content.
 *
 * The port and the history-buffer code are MIT-licensed; please keep the
 * Blur Busters credit.
 */

#include "ReShade.fxh"

//------------------------------------------------------------------------------
// Display configuration

uniform int DisplayRefreshRate <
    ui_type = "combo";
    ui_label = "Display Refresh Rate";
    ui_tooltip = "Fallback when gamescope's real refresh isn't available.";
    ui_items = "60 Hz\0" "75 Hz\0" "100 Hz\0" "120 Hz\0" "144 Hz\0"
               "165 Hz\0" "240 Hz\0" "360 Hz\0" "Custom\0";
> = 6; // 240 Hz (fallback; auto-detect overrides this when available)

uniform int DisplayType <
    ui_type = "combo";
    ui_label = "Display Type";
    ui_tooltip = "Only affects the LCD anti-retention slew, which is skipped on OLED/Custom.";
    ui_items = "LCD Standard\0" "LCD Fast\0" "LCD Ultra Fast\0" "OLED\0" "Custom\0";
> = 2; // LCD Ultra Fast (foolproof for LCDs; OLED users select OLED to skip the slew)

uniform float CustomRefreshRate <
    ui_type = "drag";
    ui_min = 60.0; ui_max = 1000.0; ui_step = 1.0;
    ui_label = "Custom Refresh Rate";
> = 480.0;

//------------------------------------------------------------------------------
// gamescope-provided sources

uniform int FrameCount < source = "framecount"; >;

// gamescope's real output refresh in millihertz (480 Hz -> 480000). Must be uint:
// the value is copied as a raw 32-bit int and a float would misread the bits.
uniform uint GamescopeRefreshMhz < source = "gamescope_refresh_mhz"; >;

// Asks gamescope to repaint every vblank so the beam advances on static content.
// Referenced in the capture pass so the FX optimiser keeps it (which sets the flag).
uniform bool GamescopeAlwaysPaint < source = "gamescope_always_paint"; >;

uniform bool AutoDetectRefreshRate <
    ui_label = "Auto-Detect Refresh Rate (gamescope)";
    ui_tooltip = "Use gamescope's real output refresh; falls back to the manual setting.";
> = true;

//------------------------------------------------------------------------------
// Tunables (reference #defines exposed at runtime)

uniform float RuntimeGamma <
    ui_type = "drag"; ui_min = 1.0; ui_max = 3.0; ui_step = 0.01;
    ui_label = "Gamma";
    ui_tooltip = "Must match the display EOTF. 2.4 = standard sRGB. Prevents banding.";
> = 2.4;

uniform float RuntimeGainVsBlur <
    ui_type = "drag"; ui_min = 0.01; ui_max = 1.0; ui_step = 0.025;
    ui_label = "Brightness vs Clarity";
    ui_tooltip = "Lower = less motion blur, dimmer. ~0.7 for 240Hz+, ~0.5 for 120Hz.";
> = 0.7;

uniform float RuntimeFpsDivisor <
    ui_type = "drag"; ui_min = 0.01; ui_max = 1.0; ui_step = 0.01;
    ui_label = "FPS Divisor (slow-mo / debug)";
    ui_tooltip = "1.0 = realtime. <1 slows the simulation (0.1 = 10%, 0.02 = framestep).";
> = 1.0;

uniform bool RuntimeLCDAntiRetention <
    ui_label = "LCD Anti-Retention";
    ui_tooltip = "Nudges frames-per-Hz off an even integer to avoid LCD polarity-inversion retention. Skipped on OLED/Custom.";
> = true;

uniform float RuntimeLCDSlew <
    ui_type = "drag"; ui_min = 0.0; ui_max = 150.0; ui_step = 10.0;
    ui_label = "LCD Anti-Retention Slew";
> = 1.0;

uniform float LCDInversionCompensationSlew <
    ui_type = "drag"; ui_min = 0.001; ui_max = 0.05; ui_step = 0.001;
    ui_label = "LCD Inversion Compensation Slew";
> = 0.001;

uniform float RuntimePosOffset <
    ui_type = "drag"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_label = "Raster Position Offset";
    ui_tooltip = "Shifts the beam phase (0..1 = one screen height).";
> = 0.0;

uniform int ScanDirection <
    ui_type = "combo";
    ui_label = "Scan Direction";
    ui_tooltip = "Top-to-bottom matches a real CRT. Global refresh removes the rolling band (no per-band artifacts, but the whole screen flickers together).";
    ui_items = "Global Refresh\0" "Top to Bottom\0" "Bottom to Top\0"
               "Left to Right\0" "Right to Left\0";
> = 1; // Top to Bottom

uniform bool EnableSplitscreen <
    ui_label = "Splitscreen Compare";
    ui_tooltip = "Left half simulated, right half brightness-matched original.";
> = false;

#define SPLITSCREEN_BORDER_PX 2

//------------------------------------------------------------------------------
// Timing

float GetRefreshRate()
{
    if (AutoDetectRefreshRate)
    {
        float hz = float(GamescopeRefreshMhz) / 1000.0;
        if (hz >= 24.0 && hz <= 1000.0)   // 0 = source unavailable
            return hz;
    }
    switch (DisplayRefreshRate)
    {
        case 0: return 60.0;  case 1: return 75.0;  case 2: return 100.0;
        case 3: return 120.0; case 4: return 144.0; case 5: return 165.0;
        case 6: return 240.0; case 7: return 360.0; case 8: return CustomRefreshRate;
        default: return 240.0;
    }
}

// Frames per simulated 60 Hz CRT cycle, after the optional LCD anti-retention
// nudge. Used by every pass so beam phase and history-bank boundaries agree.
float GetFramesPerHz()
{
    float fph = GetRefreshRate() / 60.0;

    // Reference does this whenever LCD_ANTI_RETENTION is on; we also gate it on
    // LCD display types so it's a no-op on OLED, where it would only turn a clean
    // integer fph (eg. 8.0) into 8.001 and reintroduce non-integer cadence flicker.
    if (RuntimeLCDAntiRetention && DisplayType <= 2)
    {
        bool evenInt = (floor(fph) == fph) && (floor(fph * 0.5) == fph * 0.5);
        if (evenInt)
            fph += LCDInversionCompensationSlew * RuntimeLCDSlew;
    }
    return fph;
}

float GetEffectiveFrame() { return floor(float(FrameCount) * RuntimeFpsDivisor); }
float GetHzCounter()      { return floor(GetEffectiveFrame() / GetFramesPerHz()); }

// True on the first frame of a new 60 Hz cycle (when the Hz counter advances).
bool IsCycleBoundary()
{
    float fph = GetFramesPerHz();
    float f   = GetEffectiveFrame();
    return floor(f / fph) != floor((f - 1.0) / fph);
}

//------------------------------------------------------------------------------
// sRGB <-> linear (gamma correct the photon integration), from the reference

float3 Srgb2Linear(float3 c)
{
    float3 lo = c / 12.92;
    float3 hi = pow((c + 0.055) / 1.055, RuntimeGamma);
    return float3(c.r > 0.04045 ? hi.r : lo.r,
                  c.g > 0.04045 ? hi.g : lo.g,
                  c.b > 0.04045 ? hi.b : lo.b);
}

float3 Linear2Srgb(float3 c)
{
    float3 lo = c * 12.92;
    float3 hi = 1.055 * pow(c, 1.0 / RuntimeGamma) - 0.055;
    return float3(c.r > 0.0031308 ? hi.r : lo.r,
                  c.g > 0.0031308 ? hi.g : lo.g,
                  c.b > 0.0031308 ? hi.b : lo.b);
}

//------------------------------------------------------------------------------
// Beam scan direction -> tubePos (where the beam starts each cycle = 0).
// ReShade's texcoord origin is top-left, so the vertical cases are flipped vs
// the Shadertoy reference (bottom-left uv) to keep the same physical direction.
float GetTubePos(float2 uv)
{
    switch (ScanDirection)
    {
        case 0: return 0.0;         // Global refresh (no rolling band)
        case 1: return uv.y;        // Top to bottom
        case 2: return 1.0 - uv.y;  // Bottom to top
        case 3: return uv.x;        // Left to right
        case 4: return 1.0 - uv.x;  // Right to left
        default: return uv.y;
    }
}

//------------------------------------------------------------------------------
// Frame history. Three persistent textures hold the source frame for the
// current and previous two 60 Hz cycles; bank (HzCounter % 3) is the current
// cycle. Each is overwritten only at its own cycle boundary and held otherwise.
// (Requires the gamescope build that persists ReShade textures across frames.)
texture texBank0 { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RGBA8; };
texture texBank1 { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RGBA8; };
texture texBank2 { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RGBA8; };
sampler sBank0 { Texture = texBank0; };
sampler sBank1 { Texture = texBank1; };
sampler sBank2 { Texture = texBank2; };

// Snapshot the BackBuffer into bank k, but only at bank k's own cycle boundary.
// Keep/replace is done through the blend unit (out = src*src.a + dst*(1-src.a)),
// so the bank persists without reading the texture we're writing.
//   src.a = 1 -> take this frame ; src.a = 0 -> keep the bank
float4 CaptureBank(float2 uv, int k)
{
    int slot = int(GetHzCounter()) % 3;
    float replace = (IsCycleBoundary() && slot == k) ? 1.0 : 0.0;
    float3 src = tex2D(ReShade::BackBuffer, uv).rgb;
    src += GamescopeAlwaysPaint ? 1e-6 : 0.0; // keep the uniform from being optimised out
    return float4(src, replace);
}

float4 PS_CaptureBank0(float4 p : SV_Position, float2 uv : TEXCOORD) : SV_Target { return CaptureBank(uv, 0); }
float4 PS_CaptureBank1(float4 p : SV_Position, float2 uv : TEXCOORD) : SV_Target { return CaptureBank(uv, 1); }
float4 PS_CaptureBank2(float4 p : SV_Position, float2 uv : TEXCOORD) : SV_Target { return CaptureBank(uv, 2); }

// Source frame for a given Hz cycle, read from the bank that holds it. Black for
// cycles outside the [current-2, current] window the simulation integrates over.
float3 GetPixelFromOrigFrame(float2 uv, float getFromHz, float currentHz)
{
    if (getFromHz > currentHz || getFromHz < currentHz - 2.0)
        return 0.0;

    int bank = int(getFromHz) % 3;
    if (bank < 0) bank += 3;

    float px = BUFFER_RCP_WIDTH;
    float2 sampleUV = uv;
    sampleUV.x = frac (uv.x + px * 0.1) - px * 0.1;
    float4 lod = float4(sampleUV, 0.0, 0.0);

    if (bank == 0) return tex2Dlod(sBank0, lod).rgb;
    if (bank == 1) return tex2Dlod(sBank1, lod).rgb;
    return tex2Dlod(sBank2, lod).rgb;
}

//------------------------------------------------------------------------------
// CRT rolling-scan + per-pixel BFI, from the reference. Brighter pixels spread
// their light over more of the cycle (variable MPRT / phosphor-fade behaviour).

// Overlap of one channel's three trailing cycles with the lit beam window.
float BeamChannel(float Lprev2, float Lprev1, float Lcurr,
                  float tubeFrame, float fStart, float fEnd, float framesPerHz)
{
    float sP2 = tubeFrame - framesPerHz, eP2 = sP2 + Lprev2;
    float sP1 = tubeFrame,               eP1 = sP1 + Lprev1;
    float sC  = tubeFrame + framesPerHz, eC  = sC  + Lcurr;   // +fph fixes the top-edge seam

    float oP2 = max(0.0, min(eP2, fEnd) - max(sP2, fStart));
    float oP1 = max(0.0, min(eP1, fEnd) - max(sP1, fStart));
    float oC  = max(0.0, min(eC,  fEnd) - max(sC,  fStart));
    return oP2 + oP1 + oC;
}

float3 GetPixelFromSimulatedCRT(float2 uv, float crtRasterPos, float crtHzCounter, float framesPerHz)
{
    float3 prev2 = Srgb2Linear(GetPixelFromOrigFrame(uv, crtHzCounter - 2.0, crtHzCounter));
    float3 prev1 = Srgb2Linear(GetPixelFromOrigFrame(uv, crtHzCounter - 1.0, crtHzCounter));
    float3 curr  = Srgb2Linear(GetPixelFromOrigFrame(uv, crtHzCounter,       crtHzCounter));

    // Per-channel "photon budget": lit interval length scales with framesPerHz so
    // the per-cycle time average integrates back to ~gain * original.
    float scale = framesPerHz * RuntimeGainVsBlur;
    float3 cP2 = prev2 * scale, cP1 = prev1 * scale, cC = curr * scale;

    float tubeFrame = GetTubePos(uv) * framesPerHz;
    float fStart    = crtRasterPos * framesPerHz;
    float fEnd      = fStart + 1.0;

    float3 result;
    result.r = BeamChannel(cP2.r, cP1.r, cC.r, tubeFrame, fStart, fEnd, framesPerHz);
    result.g = BeamChannel(cP2.g, cP1.g, cC.g, tubeFrame, fStart, fEnd, framesPerHz);
    result.b = BeamChannel(cP2.b, cP1.b, cC.b, tubeFrame, fStart, fEnd, framesPerHz);
    return Linear2Srgb(result);
}

//------------------------------------------------------------------------------
// Main pass

float4 PS_CRTBeamSimulator(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
    float framesPerHz   = GetFramesPerHz();
    float effectiveFrame = GetEffectiveFrame();
    float crtRasterPos  = frac(frac(effectiveFrame / framesPerHz) + RuntimePosOffset);
    float crtHzCounter  = floor(effectiveFrame / framesPerHz);

    if (EnableSplitscreen)
    {
        float borderDist = abs(texcoord.x - 0.5) * BUFFER_WIDTH;
        if (borderDist < SPLITSCREEN_BORDER_PX)
            return float4(0.0, 0.0, 0.0, 1.0);

        if (texcoord.x > 0.5)
        {
            // Brightness-matched original (same gain as the sim's time average).
            float3 orig = Srgb2Linear(GetPixelFromOrigFrame(texcoord, crtHzCounter, crtHzCounter)) * RuntimeGainVsBlur;
            return float4(saturate(Linear2Srgb(orig)), 1.0);
        }
    }

    float3 color = GetPixelFromSimulatedCRT(texcoord, crtRasterPos, crtHzCounter, framesPerHz);
    return float4(saturate(color), 1.0);
}

//------------------------------------------------------------------------------
// Technique: capture the three history banks (snapshot-at-boundary via alpha
// blend), then simulate the beam reading those banks.

technique CRTBeamSimulator
{
    pass Capture0 {
        VertexShader = PostProcessVS; PixelShader = PS_CaptureBank0;
        RenderTarget = texBank0; ClearRenderTargets = false;
        BlendEnable = true; SrcBlend = SRCALPHA; DestBlend = INVSRCALPHA; BlendOp = ADD;
    }
    pass Capture1 {
        VertexShader = PostProcessVS; PixelShader = PS_CaptureBank1;
        RenderTarget = texBank1; ClearRenderTargets = false;
        BlendEnable = true; SrcBlend = SRCALPHA; DestBlend = INVSRCALPHA; BlendOp = ADD;
    }
    pass Capture2 {
        VertexShader = PostProcessVS; PixelShader = PS_CaptureBank2;
        RenderTarget = texBank2; ClearRenderTargets = false;
        BlendEnable = true; SrcBlend = SRCALPHA; DestBlend = INVSRCALPHA; BlendOp = ADD;
    }
    pass Main {
        VertexShader = PostProcessVS; PixelShader = PS_CRTBeamSimulator;
    }
}
