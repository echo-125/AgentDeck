//! Control ids and the static layout tables for the main window.
//!
//! Keeping the geometry as data (instead of a chain of `MoveWindow` calls) means
//! the DPI-scaled relayout is one loop, and the tab contents can be laid out
//! relative to the tab control's client rect.

/// DPI-independent coordinates, scaled by the window's current DPI at layout.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Rect {
    pub x: i32,
    pub y: i32,
    pub w: i32,
    pub h: i32,
}

impl Rect {
    pub const fn new(x: i32, y: i32, w: i32, h: i32) -> Self {
        Rect { x, y, w, h }
    }

    /// Anchored to the right edge: grows leftward as the window widens.
    pub fn right_of(container_w: i32, w: i32, margin: i32, y: i32, h: i32) -> Self {
        Rect::new(container_w - margin - w, y, w, h)
    }

    pub fn scaled(self, dpi: u32) -> Rect {
        let s = |v: i32| (v as f64 * dpi as f64 / 96.0).round() as i32;
        Rect::new(s(self.x), s(self.y), s(self.w), s(self.h))
    }
}

pub mod id {
    // Status bar
    pub const STATUS: i32 = 100;
    pub const BTN_TOGGLE_INJECT: i32 = 101;
    pub const BTN_TOGGLE_ENTER: i32 = 102;

    // Tab control
    pub const TABS: i32 = 200;

    // Tab 1: monitor
    pub const MON_DEVICES: i32 = 300;
    pub const MON_METER: i32 = 301;
    pub const MON_LAST: i32 = 302;
    pub const MON_HISTORY: i32 = 303;
    pub const MON_TEXT: i32 = 304;
    pub const MON_BTN_COPY: i32 = 305;
    pub const MON_BTN_PLAY: i32 = 306;
    pub const MON_BTN_RERUN: i32 = 307;
    pub const MON_BTN_SAVE: i32 = 308;
    pub const MON_BTN_EXPORT: i32 = 309;
    pub const MON_BTN_CLEAR: i32 = 310;
    pub const MON_BTN_MIC: i32 = 311;
    pub const MON_BTN_WAV: i32 = 312;
    pub const MON_BTN_TOGGLE_HIST: i32 = 313;

    // Tab 2: models
    pub const MOD_LIST: i32 = 400;
    pub const MOD_NOTE: i32 = 401;
    pub const MOD_BTN_START: i32 = 402;
    pub const MOD_BTN_STOP: i32 = 403;
    pub const MOD_BTN_RESTART: i32 = 404;
    pub const MOD_BTN_IMPORT: i32 = 405;
    pub const MOD_BTN_SAVE_NOTE: i32 = 407;
    pub const MOD_STATUS: i32 = 408;
    pub const MOD_BTN_BACKEND: i32 = 409;

    // Tab 3: parameters
    pub const PAR_LANG: i32 = 500;
    pub const PAR_TEMP: i32 = 501;
    pub const PAR_BEST_OF: i32 = 502;
    pub const PAR_BEAM: i32 = 503;
    pub const PAR_THREADS: i32 = 504;
    pub const PAR_NF: i32 = 505;
    pub const PAR_RMS: i32 = 506;
    pub const PAR_MINVOICE: i32 = 507;
    pub const PAR_NORM: i32 = 508;
    pub const PAR_MAXGAIN: i32 = 509;
    pub const PAR_PROMPT: i32 = 510;
    pub const PAR_TERMS: i32 = 511;
    pub const PAR_PRESET: i32 = 512;
    pub const PAR_BTN_APPLY: i32 = 513;
    pub const PAR_BTN_SAVE_PRESET: i32 = 514;
    pub const PAR_BTN_RESET: i32 = 515;
    pub const PAR_CORRECT: i32 = 516;
    pub const PAR_PROMPT_LABEL: i32 = 517;
    pub const PAR_TERMS_LABEL: i32 = 518;
    pub const PAR_LABEL: i32 = 520;

    // Tab 4: system settings
    pub const SYS_GRP_STARTUP: i32 = 600;
    pub const SYS_AUTOSTART: i32 = 601;
    pub const SYS_AUTO_ENGINE: i32 = 602;
    pub const SYS_SAVE_WAV: i32 = 603;

    pub const SYS_GRP_MINI: i32 = 610;
    pub const SYS_MINI_ENABLE: i32 = 611;
    pub const SYS_MINI_MODE_LBL: i32 = 612;
    pub const SYS_MINI_MODE: i32 = 613;
    pub const SYS_MINI_OPACITY_LBL: i32 = 614;
    pub const SYS_MINI_OPACITY: i32 = 615;

    pub const SYS_GRP_NET: i32 = 620;
    pub const SYS_TCP_PORT_LBL: i32 = 621;
    pub const SYS_TCP_PORT: i32 = 622;
    pub const SYS_GW_ENABLE: i32 = 623;
    pub const SYS_GW_PORT_LBL: i32 = 624;
    pub const SYS_GW_PORT: i32 = 625;
    pub const SYS_TOKEN_LBL: i32 = 626;
    pub const SYS_TOKEN: i32 = 627;
    pub const SYS_NET_HINT: i32 = 628;

    pub const SYS_GRP_INJECT: i32 = 630;
    pub const SYS_IMG_MODE_LBL: i32 = 631;
    pub const SYS_IMG_MODE: i32 = 632;
    pub const SYS_TRASH_PUNC_LBL: i32 = 633;
    pub const SYS_TRASH_PUNC: i32 = 634;

    pub const SYS_BTN_OPEN_DIR: i32 = 640;
    pub const SYS_BTN_OPEN_CFG: i32 = 641;
    pub const SYS_BTN_SAVE: i32 = 642;

    // Tray menu
    pub const TRAY_OPEN: i32 = 900;
    pub const TRAY_TOGGLE_INJECT: i32 = 901;
    pub const TRAY_TOGGLE_ENGINE: i32 = 902;
    pub const TRAY_QUIT: i32 = 903;
    pub const TRAY_TOGGLE_MINI: i32 = 904;

    // Mini window context menu
    pub const MINI_OPEN: i32 = 910;
    pub const MINI_TOGGLE_MODE: i32 = 911;
    pub const MINI_TOGGLE_INJECT: i32 = 912;
    pub const MINI_TOGGLE_ENTER: i32 = 913;
    pub const MINI_HIDE: i32 = 914;
    pub const MINI_QUIT: i32 = 915;
    pub const MINI_TOGGLE_MAIN: i32 = 916;
}

pub const TAB_TITLES: [&str; 4] = ["监控与记录", "模型管理", "参数微调", "系统设置"];

/// Number of columns (1 through `max_cols`, clipped to 3) for the parameter
/// grid that still leaves every field at least `min_field_w` wide once the
/// label column and the gaps are reserved.
///
/// Fixed three-column tables overlap the neighbouring cell as soon as a DPI or
/// window width makes `label_w + min_field_w` wider than a cell; deriving the
/// column count from the measured label width avoids that at every DPI.
pub fn param_grid_columns(
    available_w: i32,
    label_w: i32,
    min_field_w: i32,
    gap: i32,
    max_cols: i32,
) -> i32 {
    let max_cols = max_cols.clamp(1, 3);
    let mut cols = 1;
    for c in 2..=max_cols {
        let cell = (available_w - gap * (c - 1)) / c;
        if cell >= label_w + min_field_w {
            cols = c;
        }
    }
    cols
}

/// Column widths for the history list. The text column absorbs the remaining
/// width at relayout time, so these are the *minimum* widths for the fixed ones.
pub const HISTORY_COLUMNS: [(&str, i32); 5] = [
    ("时间", 64),
    ("设备", 84),
    ("时长", 48),
    ("耗时", 54),
    ("文本", 200),
];

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scaling_is_identity_at_96_dpi() {
        let r = Rect::new(10, 20, 30, 40);
        assert_eq!(r.scaled(96), r);
    }

    #[test]
    fn scaling_doubles_at_192_dpi() {
        let r = Rect::new(10, 20, 30, 40).scaled(192);
        assert_eq!(r, Rect::new(20, 40, 60, 80));
    }

    #[test]
    fn right_anchored_rects_track_the_container_width() {
        let narrow = Rect::right_of(560, 100, 12, 10, 24);
        let wide = Rect::right_of(800, 100, 12, 10, 24);
        assert_eq!(narrow.x, 448);
        assert_eq!(wide.x, 688);
        assert_eq!(narrow.w, wide.w);
    }

    #[test]
    fn control_ids_are_unique() {
        let ids = [
            id::STATUS,
            id::BTN_TOGGLE_INJECT,
            id::BTN_TOGGLE_ENTER,
            id::TABS,
            id::MON_DEVICES,
            id::MON_METER,
            id::MON_LAST,
            id::MON_HISTORY,
            id::MON_TEXT,
            id::MON_BTN_COPY,
            id::MON_BTN_PLAY,
            id::MON_BTN_RERUN,
            id::MON_BTN_SAVE,
            id::MON_BTN_EXPORT,
            id::MON_BTN_CLEAR,
            id::MON_BTN_MIC,
            id::MON_BTN_WAV,
            id::MON_BTN_TOGGLE_HIST,
            id::MOD_LIST,
            id::MOD_NOTE,
            id::MOD_BTN_START,
            id::MOD_BTN_STOP,
            id::MOD_BTN_RESTART,
            id::MOD_BTN_IMPORT,
            id::MOD_BTN_SAVE_NOTE,
            id::MOD_STATUS,
            id::MOD_BTN_BACKEND,
            id::PAR_LANG,
            id::PAR_TEMP,
            id::PAR_BEST_OF,
            id::PAR_BEAM,
            id::PAR_THREADS,
            id::PAR_NF,
            id::PAR_RMS,
            id::PAR_MINVOICE,
            id::PAR_NORM,
            id::PAR_MAXGAIN,
            id::PAR_PROMPT,
            id::PAR_TERMS,
            id::PAR_PRESET,
            id::PAR_BTN_APPLY,
            id::PAR_BTN_SAVE_PRESET,
            id::PAR_BTN_RESET,
            id::PAR_CORRECT,
            id::PAR_PROMPT_LABEL,
            id::PAR_TERMS_LABEL,
            id::SYS_GRP_STARTUP,
            id::SYS_AUTOSTART,
            id::SYS_AUTO_ENGINE,
            id::SYS_SAVE_WAV,
            id::SYS_GRP_MINI,
            id::SYS_MINI_ENABLE,
            id::SYS_MINI_MODE_LBL,
            id::SYS_MINI_MODE,
            id::SYS_MINI_OPACITY_LBL,
            id::SYS_MINI_OPACITY,
            id::SYS_GRP_NET,
            id::SYS_TCP_PORT_LBL,
            id::SYS_TCP_PORT,
            id::SYS_GW_ENABLE,
            id::SYS_GW_PORT_LBL,
            id::SYS_GW_PORT,
            id::SYS_TOKEN_LBL,
            id::SYS_TOKEN,
            id::SYS_NET_HINT,
            id::SYS_GRP_INJECT,
            id::SYS_IMG_MODE_LBL,
            id::SYS_IMG_MODE,
            id::SYS_TRASH_PUNC_LBL,
            id::SYS_TRASH_PUNC,
            id::SYS_BTN_OPEN_DIR,
            id::SYS_BTN_OPEN_CFG,
            id::SYS_BTN_SAVE,
            id::TRAY_OPEN,
            id::TRAY_TOGGLE_INJECT,
            id::TRAY_TOGGLE_ENGINE,
            id::TRAY_TOGGLE_MINI,
            id::TRAY_QUIT,
            id::MINI_OPEN,
            id::MINI_TOGGLE_MODE,
            id::MINI_TOGGLE_INJECT,
            id::MINI_TOGGLE_ENTER,
            id::MINI_HIDE,
            id::MINI_QUIT,
            id::MINI_TOGGLE_MAIN,
        ];
        let mut seen = std::collections::HashSet::new();
        for v in ids {
            assert!(seen.insert(v), "duplicate control id {v}");
        }
    }

    #[test]
    fn history_columns_fit_the_default_width() {
        let total: i32 = HISTORY_COLUMNS.iter().map(|(_, w)| w).sum();
        assert!(
            total <= 560,
            "columns total {total}px exceeds the default window"
        );
    }

    #[test]
    fn parameter_grid_uses_three_columns_at_96_dpi() {
        // 96 DPI: measured label column ~96 px, minimum field 64 px, gap 8 px.
        assert_eq!(param_grid_columns(544, 96, 64, 8, 3), 3);
    }

    #[test]
    fn parameter_grid_never_crowds_fields_at_144_dpi() {
        // 144 DPI: measured label column ~146 px, minimum field 96 px, gap 12 px.
        let cols = param_grid_columns(544, 146, 96, 12, 3);
        assert_eq!(cols, 2);
        let cell = (544 - 12 * (cols - 1)) / cols;
        assert!(cell >= 146 + 96, "cell {cell} cannot hold label + field");
    }

    #[test]
    fn parameter_grid_falls_back_to_one_column_when_narrow() {
        assert_eq!(param_grid_columns(300, 146, 96, 12, 3), 1);
        assert_eq!(param_grid_columns(200, 100, 60, 8, 1), 1);
    }
}
