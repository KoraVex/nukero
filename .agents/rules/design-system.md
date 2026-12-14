---
trigger: glob
globs: "app/VPNGuardApp/**/*.swift"
---

# VPNGuardApp Design System Rules (Sakuga VFX • macOS 14+ SwiftUI / AppKit)

Sakuga is VPNGuard's own design system, maintained in this repository with no external runtime, package, or upstream to stay in sync with: evolve it freely, but through these rules and its tokens. These rules govern all UI work in `app/VPNGuardApp/` and must be followed for every new screen, sheet, popover, or component so the Sakuga VFX aesthetic is preserved and never regresses to generic macOS vibrancy.

## 1. Single Source of Truth: `SakugaTheme`, `VGTokens` & `VGComponentTokens`
- **Always** use `SakugaTheme` (`Views/Sakuga/SakugaTheme.swift`) and `VGTokens` / `VGComponentTokens` (`Views/Common/DesignTokens.swift`) for colors, borders, hard shadows, typography, spacing, and radii.
- **Never** hardcode raw `Color(red:green:blue:)`, `.white`, `.black`, `.orange`, `.green`, `.indigo`, or arbitrary spacing/radius literals in views.
- **Opaque Paper & Ink (No Blur / Vibrancy):** Never use `.regularMaterial`, `.ultraThinMaterial`, or translucent macOS blur over Sakuga surfaces. Surfaces must be crisp, opaque **Paper & Ink** (`#FFFFFF` / `#F8F7FD` with `#1D1A4A` ink outline and `#B8B3FF` hard offset shadow in Light mode) or **Midnight Ink** (`#1D1A3C` / `#13112A` with `#F2F0FF` ink outline and `#4A409E` hard offset shadow in Dark mode).
- **Never** use `VGTheme` (removed). Use `VGTokens` / `VGComponentTokens` / `SakugaTheme` exclusively.

## 2. Sakuga VFX Architecture & Performance Invariants
- **Native Canvas Overlay:** All particles, bursts, smoke puffs, slashes, and vector manga SFX (`ドン!`, `カチッ`, `シュッ`, `ポン`, `ズザッ`, `ゴゴゴゴ`) are rendered on a single non-interactive `Canvas` inside `SakugaStageContainer` (`Views/Sakuga/SakugaStageOverlay.swift`) with `.allowsHitTesting(false)` and `TimelineView(.animation(paused: !engine.hasActiveEffects))`. Never embed `WKWebView`.
- **View-Tree Isolation:** `SakugaStageContainer` must hold the `@Observable` `SakugaFXEngine` inside its lazy `@StateObject` `EngineHolder` (a plain box that publishes nothing) and only `SakugaCanvasLayer` may read `engine.hasActiveEffects`; per-frame engine state stays `@ObservationIgnored`, so `idle <-> active` transitions never re-evaluate child SwiftUI views.
- **Spring `dt` Clamping:** `SakugaSpring.step(dt:)` and `sfx` springs must clamp `dt` to `min(dt, 1.0 / 20.0)` so macOS sleep/wake spikes never cause thousands of sub-step iterations.
- **Sprite Caching:** `SakugaToggleSprites` (`43` frames) must be decoded and downsampled (`212×230`) off the main thread via `SakugaToggleSpriteCache.shared.ensureLoaded()`, with a crisp vector Sakuga fallback if frames are still loading or unavailable (never `fatalError`).
- **Popover Clearance:** `MenuBarExtraView` must use `SakugaStageContainer(isPopover: true)` with generous inner padding so `NSPopover` bounds do not clip bursts or liquid toggle splashes.

## 3. Sakuga Controls, Drama Tiers & Keyboard Focus
- **Controls:** Use `SakugaButton`, `SakugaToggle`, `SakugaCompactToggle`, `SakugaCheckbox`, `SakugaTabs`, `SakugaProgress`, `SakugaCompactSpinner`, and `ToastView` (`Views/Sakuga/SakugaControls.swift` & `Views/Common/ToastView.swift`) instead of generic `.borderedProminent` buttons, `.toggleStyle(.switch)`, or segmented `Picker`s. Use `SakugaToggle` for the primary VPN power switch and `SakugaCompactToggle` for dense lists/settings.
  - **Tier 1 (High Impact — burst + shards + puffs + `don`):** Main VPN power toggle/button, PF Kill-Switch / `Apply` rules, Diagnostics run, Update apply.
  - **Tier 2 (Medium Impact — ticks/puff + `kachi`/`zuza`):** Server switching, tab switching (`SakugaTabs`), secondary toolbar actions, `ToastView` landing.
  - **Tier 3 (Light Impact — squash/stretch only):** Dense checkboxes (`lightMode: true`), search/filter inputs, log scrolling.
- **Keyboard Focus & Pointer Clicks:** Sakuga controls use `.buttonStyle(.plain)` with `.focusable()` + `@FocusState` to draw a visible `SakugaTheme.accent` focus ring for keyboard navigation (`Tab`), while clearing `isFocused = false` on mouse/pointer click so focus rings do not linger after pointer clicks.
- **Interactive Rows:** Never rely solely on `.onTapGesture` for row actions; provide focusable `Button` controls and `.accessibilityAction(...)`.

## 4. Accessibility, Reduced Motion & Quiet Mode
- **Reduced Motion & Quiet Mode:** Both `@Environment(\.accessibilityReduceMotion)` and `@AppStorage("sakugaQuietMode")` ("Тихий режим" in the sidebar) must disable all particles and manga lettering while preserving state changes, Paper & Ink styling, and gentle transitions.
- **WCAG AA Contrast:** Maintain **≥ 4.5:1** contrast for normal text and **≥ 3:1** for icons/UI boundaries in both Light and Dark appearances. Use `VGTokens.Colors.statusProtectedFill` for white text on green CTAs.
- **VoiceOver & Dynamic Type:** Use `VGTokens.Typography` semantic font styles. Every icon-only button must have an explicit `.accessibilityLabel(...)`; purely decorative icons/dots must have `.accessibilityHidden(true)`. Use SF Symbols or typographic codes instead of emojis.

## 5. Unified States & `820pt` Responsiveness
- **Loading / Empty / Error:** Use `VGLoadingStateView`, `VGEmptyStateView`, `VGErrorBanner`, and `SakugaProgress` instead of ad-hoc spinners or inline error boxes.
- **Minimum Window Width (`820pt`):** Horizontal toolbars, filter bars, and toggle grids must use `ViewThatFits(in: .horizontal)` or `LazyVGrid` so labels and hard shadows never clip at `820pt`.
- **Overlay Clearance:** Floating `ToastView` overlays must remain offset above `VGUnsavedChangesBar` whenever `vm.hasUnappliedChanges` is `true`.
