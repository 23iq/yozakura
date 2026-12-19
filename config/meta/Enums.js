.pragma library
.import "../../modules/bar/BarLayout.js" as BarLayout
.import "../../modules/bar/workspaces/WorkspaceNumerals.js" as WorkspaceNumerals
.import "../../modules/bar/workspaces/indicators/IndicatorStyles.js" as IndicatorStyles
.import "../../modules/bar/workspaces/branch/BranchGeometry.js" as BranchGeometry
.import "../../modules/components/surfaceeffects/SurfaceEffects.js" as SurfaceEffects
.import "../../modules/desktop/clockstyles/ClockStyleRegistry.js" as ClockStyles
.import "../../modules/lockscreen/styles/LockStyleRegistry.js" as LockStyles
.import "../../modules/desktop/widgets/WidgetRegistry.js" as WidgetRegistry
.import "../../modules/services/voice/VoiceModel.js" as VoiceModel
.import "../../modules/widgets/launcher/Providers.js" as LauncherProviders
.import "../../modules/notifications/NotificationPolicy.js" as NotificationPolicy
.import "../../modules/notifications/strips/StripLayout.js" as StripLayout
.import "../../modules/theme/AppThemes.js" as AppThemes
.import "../../modules/specials/Specials.js" as Specials

// Allowed values of enumerated config keys. Shared by ConfigValidator.js
// (runtime clamping) and config/meta/*.js (the generated settings catalog in
// assets/schema, used by `yozakura config` and the MCP config tools). Lists
// owned by a registry are read from it, so adding a clock style / lock
// screen style / numeral
// system / bar module stays one file + one entry.

var EDGES = ["top", "bottom", "left", "right"];
// The dock window has no top edge (a stored "top" is drawn at the bottom)
var DOCK_EDGES = ["bottom", "left", "right"];
var VERTICAL_EDGES = ["top", "bottom"];
var GRADIENT_TYPES = ["linear", "radial", "halftone"];
var WALLPAPER_TRANSITIONS = ["grow", "wipe", "dissolve", "fade", "random", "none"];
var BAR_STYLES = BarLayout.STYLES;
var BAR_MODULES = BarLayout.MODULE_IDS;
var OVERVIEW_STYLES = ["grid", "strip", "scroll"];
var WALLPAPER_MODES = ["fill", "panorama"];
var PILL_STYLES = ["default", "squished"];
var NOTCH_STYLES = ["attached", "island", "pill"];
var ALIGNS = ["start", "center", "end"];
var DOCK_THEMES = ["default", "floating", "integrated"];
var DOCK_INDICATORS = ["dot", "line", "glow", "brush"];
var EXPAND_ON = ["hover", "click"];
var NOTCH_MEDIA_STYLES = ["row", "artwork"];
var ACTIVITY_PRESENTATIONS = ["notch", "islands", "off"];
var NO_MEDIA_DISPLAY = ["userHost", "compositor", "custom"];
var COMPOSITOR_LAYOUTS = ["dwindle", "master", "scrolling"];
var AI_SELECTION_OUTPUTS = ["replace", "clipboard", "sidebar"];
var SIDES = ["left", "right"];
var TEMPERATURE_UNITS = ["C", "F"];
var VOICE_ACTIVATIONS = VoiceModel.ACTIVATIONS;
var VOICE_TYPING_METHODS = VoiceModel.TYPING_METHODS;
var VOICE_MODELS = VoiceModel.MODELS;
var VOICE_LANGUAGES = VoiceModel.LANGUAGES;
var CLOCK_POSITIONS = ClockStyles.POSITIONS;
var NOTIFICATION_PRESENTATIONS = NotificationPolicy.PRESENTATIONS;
var NOTIFICATION_POSITIONS = NotificationPolicy.POSITIONS;
var NOTIFICATION_RULE_ACTIONS = NotificationPolicy.RULE_ACTIONS;
var NOTIFICATION_STRIP_MATERIALS = StripLayout.MATERIALS;
var NOTIFICATION_STRIP_EDGES = StripLayout.EDGES;
var THEMED_APPS = AppThemes.ids();
var LOCK_TONES = LockStyles.TONES;
var CLOCK_INKS = ClockStyles.INKS;
var WIDGET_TYPES = WidgetRegistry.ids();
var WIDGET_VARIANTS = WidgetRegistry.VARIANTS;
var COLOR_ROLES = BranchGeometry.ROLES;

function clockStyles() {
    return ClockStyles.ids();
}

function lockStyles() {
    return LockStyles.ids();
}

function numeralStyles() {
    return WorkspaceNumerals.ids();
}

function indicatorStyles() {
    return IndicatorStyles.ids();
}

function branchBlossoms() {
    return BranchGeometry.SHAPES;
}

function surfaceEffects() {
    return SurfaceEffects.ids();
}

// Launcher result providers (modules/widgets/launcher/Providers.js) and the
// prefix tabs that can be turned off.
var LAUNCHER_PROVIDERS = LauncherProviders.INLINE_IDS;
var LAUNCHER_TABS = LauncherProviders.TAB_IDS;

// Special workspaces (modules/specials/Specials.js).
var SPECIAL_ACCENTS = Specials.ACCENTS;
var SPECIAL_IF_RUNNING = Specials.IF_RUNNING;

// Keyboard layout switch binds (backend/pkg/svc/compositor/devices.go maps
// each to its XKB group toggle option).
var KEYBOARD_SWITCH_BINDS = ["alt_shift", "super_space", "caps", "ctrl_shift", "none"];

// Terminal look (backend/pkg/termlook).
var TERMINAL_ENGINES = ["starship", "ohmyposh"];
var TERMINAL_GREETINGS = ["none", "fastfetch"];
// assets/terminal/fastfetch/presets.json (tests/term-fetch-model.test.cjs keeps them equal)
var TERMINAL_FETCH_PRESETS = ["sakura", "compact", "boxed", "full", "minimal", "own"];
var TERMINAL_FETCH_LOGOS = ["distro", "sakura", "custom", "none"];
var TERMINAL_SHELLS = ["login", "fish"];
var TERMINAL_CURSOR_SHAPES = ["block", "beam", "underline"];
