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

    // Tab 2: models
    pub const MOD_LIST: i32 = 400;
    pub const MOD_NOTE: i32 = 401;
    pub const MOD_BTN_START: i32 = 402;
    pub const MOD_BTN_STOP: i32 = 403;
    pub const MOD_BTN_RESTART: i32 = 404;
    pub const MOD_BTN_IMPORT: i32 = 405;
    pub const MOD_BTN_SAVE_NOTE: i32 = 407;
    pub const MOD_STATUS: i32 = 408;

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
    pub const PAR_LABEL: i32 = 520;

    // Tray menu
    pub const TRAY_OPEN: i32 = 900;
    pub const TRAY_TOGGLE_INJECT: i32 = 901;
    pub const TRAY_TOGGLE_ENGINE: i32 = 902;
    pub const TRAY_QUIT: i32 = 903;

}

pub const TAB_TITLES: [&str; 3] = ["监控与记录", "模型管理", "参数微调"];

/// Column widths for the history list. The text column absorbs the remaining
/// width at relayout time, so these are the *minimum* widths for the fixed ones.
pub const HISTORY_COLUMNS: [(&str, i32); 5] = [
    ("时间", 68),
    ("设备", 96),
    ("时长", 52),
    ("耗时", 58),
    ("文本", 260),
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
            id::STATUS, id::BTN_TOGGLE_INJECT, id::BTN_TOGGLE_ENTER, id::TABS,
            id::MON_DEVICES, id::MON_METER, id::MON_LAST, id::MON_HISTORY, id::MON_TEXT,
            id::MON_BTN_COPY, id::MON_BTN_PLAY, id::MON_BTN_RERUN, id::MON_BTN_SAVE,
            id::MON_BTN_EXPORT, id::MON_BTN_CLEAR, id::MON_BTN_MIC, id::MON_BTN_WAV,
            id::MOD_LIST, id::MOD_NOTE, id::MOD_BTN_START, id::MOD_BTN_STOP, id::MOD_BTN_RESTART,
            id::MOD_BTN_IMPORT, id::MOD_BTN_SAVE_NOTE, id::MOD_STATUS,
            id::PAR_LANG, id::PAR_TEMP, id::PAR_BEST_OF, id::PAR_BEAM, id::PAR_THREADS, id::PAR_NF,
            id::PAR_RMS, id::PAR_MINVOICE, id::PAR_NORM, id::PAR_MAXGAIN, id::PAR_PROMPT,
            id::PAR_TERMS, id::PAR_PRESET, id::PAR_BTN_APPLY, id::PAR_BTN_SAVE_PRESET,
            id::PAR_BTN_RESET, id::PAR_CORRECT, id::TRAY_OPEN, id::TRAY_TOGGLE_INJECT,
            id::TRAY_TOGGLE_ENGINE, id::TRAY_QUIT,
        ];
        let mut seen = std::collections::HashSet::new();
        for v in ids {
            assert!(seen.insert(v), "duplicate control id {v}");
        }
    }

    #[test]
    fn history_columns_fit_the_default_width() {
        let total: i32 = HISTORY_COLUMNS.iter().map(|(_, w)| w).sum();
        assert!(total <= 560, "columns total {total}px exceeds the default window");
    }
}
