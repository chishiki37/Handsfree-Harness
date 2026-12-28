//! Selecting a part of the screen: a dimmed screen to draw on, and then a
//! dashed frame around the part until a request took it.

use windows::Win32::Foundation::HWND;

use super::look::Palette;
use super::paint::{Lay, Picture, Weight};

/// Smaller than this is a click, not a part.
pub const LEAST: i32 = 8;
const HINT: &str = "Drag over the part you want to ask about.  Esc cancels.";

/// `[x, y, w, h]` between two corners, whichever was first.
pub fn between(a: [i32; 2], b: [i32; 2]) -> [i32; 4] {
    let (x, y) = (a[0].min(b[0]), a[1].min(b[1]));
    [x, y, (a[0] - b[0]).abs(), (a[1] - b[1]).abs()]
}

/// While the user draws. Points are in pixels from the screen's corner.
#[derive(Debug, Clone, Copy)]
pub struct Pick {
    pub screen: [i32; 4],
    pub scale: f32,
    pub from: Option<[i32; 2]>,
    pub to: [i32; 2],
    /// Home was in front, and comes back after it.
    pub home: bool,
    pub before: HWND,
}

impl Pick {
    /// The part drawn, in pixels of the whole desktop. None: only a click.
    pub fn area(&self) -> Option<[i32; 4]> {
        let [x, y, w, h] = between(self.from?, self.to);
        (w >= LEAST && h >= LEAST).then_some([self.screen[0] + x, self.screen[1] + y, w, h])
    }

    pub fn paint(&self, hwnd: HWND, p: &Palette) {
        let [left, top, w, h] = self.screen;
        // In pixels: what is drawn must be exactly what is taken.
        let Some(pic) = Picture::new(w, h, 1.0) else { return };
        let (w, h) = (w as f32, h as f32);
        const DIM: u32 = 0x6600_0000;
        // Almost see-through, not quite: a wholly clear pixel lets the click through.
        const CLEAR: u32 = 0x0200_0000;
        match self.from.map(|f| between(f, self.to).map(|v| v as f32)) {
            Some([x, y, sw, sh]) => {
                pic.fill([0.0, 0.0, w, y], 0.0, DIM);
                pic.fill([0.0, y + sh, w, h - y - sh], 0.0, DIM);
                pic.fill([0.0, y, x, sh], 0.0, DIM);
                pic.fill([x + sw, y, w - x - sw, sh], 0.0, DIM);
                pic.fill([x, y, sw, sh], 0.0, CLEAR);
                pic.outline([x - 1.0, y - 1.0, sw + 2.0, sh + 2.0], 0.0, p.canopy, 2.0 * self.scale);
            }
            None => {
                pic.fill([0.0, 0.0, w, h], 0.0, DIM);
                let k = self.scale;
                let (tw, th) = pic.measure(HINT, w, 14.0 * k, Weight::Bold);
                let (bw, bh) = (tw + 36.0 * k, th + 20.0 * k);
                let (x, y) = ((w - bw) / 2.0, (h - bh) / 2.0);
                pic.fill([x, y, bw, bh], 12.0 * k, p.surface | 0xFF00_0000);
                pic.text(HINT, [x, y, bw, bh], 14.0 * k, Weight::Bold, p.ink, Lay::Center);
            }
        }
        pic.show(hwnd, [left, top], 255);
    }
}

/// The dashed frame around the selected part.
pub fn mark(hwnd: HWND, area: [i32; 4], scale: f32, p: &Palette) {
    let room = (4.0 * scale).ceil() as i32;
    let [x, y, w, h] = area;
    let Some(pic) = Picture::new(w + 2 * room, h + 2 * room, 1.0) else {
        return;
    };
    let line = 2.0 * scale;
    let (l, t) = (room as f32 / 2.0, room as f32 / 2.0);
    let (r, b) = (l + (w + room) as f32, t + (h + room) as f32);
    let dash = 9.0 * scale;
    let side = |a: (f32, f32), z: (f32, f32)| {
        let long = (z.0 - a.0).hypot(z.1 - a.1);
        let at = |d: f32| {
            let k = (d / long).min(1.0);
            (a.0 + (z.0 - a.0) * k, a.1 + (z.1 - a.1) * k)
        };
        // Light under it, so it shows on any screen.
        pic.lines(&[a, z], 0xB0FF_FFFF, line);
        let mut d = 0.0;
        while d < long {
            pic.lines(&[at(d), at(d + dash)], p.canopy, line);
            d += dash * 1.7;
        }
    };
    side((l, t), (r, t));
    side((r, t), (r, b));
    side((r, b), (l, b));
    side((l, b), (l, t));
    pic.show(hwnd, [x - room, y - room], 255);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_part_is_drawn_from_any_corner_and_a_click_is_none() {
        assert_eq!(between([50, 60], [10, 20]), [10, 20, 40, 40]);
        let mut p = Pick {
            screen: [-1920, 0, 1920, 1080],
            scale: 1.0,
            from: None,
            to: [0, 0],
            home: false,
            before: HWND::default(),
        };
        assert_eq!(p.area(), None);
        p.from = Some([100, 100]);
        p.to = [105, 300];
        assert_eq!(p.area(), None);
        p.to = [20, 300];
        assert_eq!(p.area(), Some([-1900, 100, 80, 200]));
    }
}
