//! Drawings over the screen. The session thread hands them over; the windows'
//! thread paints them in one see-through window that lets every click through.

use std::time::{Duration, Instant};

use handsfree_client_core::draw::{Canvas, Draw, Drawing, MOST, MOST_KEPT, Shape};
use windows::Win32::Foundation::HWND;

use super::host::{self, Note};
use super::look::Palette;
use super::paint::{Lay, Picture, Weight};

/// One not kept fades after this long, words a little later.
const STAYS: Duration = Duration::from_secs(6);

fn until(d: &Drawing) -> Option<Instant> {
    let more = Duration::from_millis(60 * d.text.chars().count().min(400) as u64);
    let here = matches!(d.shape, Shape::Here(_));
    (!d.keep).then(|| {
        Instant::now()
            + if here {
                Duration::from_millis(1600)
            } else {
                STAYS + more
            }
    })
}

/// What is on the screen, as the session thread knows it.
#[derive(Default)]
pub struct Pad {
    on: Vec<(Option<String>, Option<Instant>)>,
}

impl Pad {
    fn tidy(&mut self) {
        let now = Instant::now();
        self.on.retain(|(_, until)| until.is_none_or(|t| t > now));
    }
}

impl Canvas for Pad {
    fn draw(&mut self, what: Draw) -> Result<(), String> {
        self.tidy();
        match &what {
            Draw::Put(d) => {
                if d.id.is_some() {
                    self.on.retain(|(id, _)| *id != d.id);
                }
                if d.keep && self.on.iter().filter(|(_, t)| t.is_none()).count() >= MOST_KEPT {
                    return Err("draw_limit".into());
                }
                if self.on.len() >= MOST {
                    match self.on.iter().position(|(_, t)| t.is_some()) {
                        Some(i) => drop(self.on.remove(i)),
                        None => return Err("draw_limit".into()),
                    }
                }
                self.on.push((d.id.clone(), until(d)));
            }
            Draw::Erase(id) => self.on.retain(|(x, _)| x.as_ref() != Some(id)),
            Draw::EraseArea(_) => {}
            Draw::Clear => self.on.clear(),
        }
        host::tell(Note::Draw(what));
        Ok(())
    }

    fn clear(&mut self) -> Vec<String> {
        self.tidy();
        if self.on.is_empty() {
            return Vec::new();
        }
        host::tell(Note::Draw(Draw::Clear));
        self.on.drain(..).map(|(id, _)| id.unwrap_or_default()).collect()
    }
}

impl Drop for Pad {
    fn drop(&mut self) {
        self.clear();
    }
}

/// The painted side.
#[derive(Default)]
pub struct Sheet {
    items: Vec<(Drawing, Option<Instant>)>,
}

/// What a drawing covers, in screen points.
fn covers(s: &Shape) -> [f64; 4] {
    let of = |points: &[(f64, f64)]| {
        let x = points.iter().map(|p| p.0);
        let y = points.iter().map(|p| p.1);
        let (l, t) = (x.clone().fold(f64::MAX, f64::min), y.clone().fold(f64::MAX, f64::min));
        [l, t, x.fold(f64::MIN, f64::max) - l, y.fold(f64::MIN, f64::max) - t]
    };
    match s {
        Shape::Box(r) | Shape::Ellipse(r) => *r,
        Shape::Line(a, b) | Shape::Arrow { from: a, to: b, .. } => of(&[*a, *b]),
        Shape::Stroke { points, .. } => of(points),
        Shape::Step(_, p) | Shape::Label(p) | Shape::Card(p) | Shape::Text(p) | Shape::Here(p) => [p.0, p.1, 1.0, 1.0],
        Shape::Answer(p) => p.map_or([0.0; 4], |p| [p.0, p.1, 1.0, 1.0]),
    }
}

impl Sheet {
    pub fn take(&mut self, what: Draw) {
        match what {
            Draw::Put(d) => {
                if d.id.is_some() {
                    self.items.retain(|(x, _)| x.id != d.id);
                }
                if matches!(d.shape, Shape::Answer(_)) {
                    self.items.retain(|(x, _)| !matches!(x.shape, Shape::Answer(_)));
                }
                if self.items.len() >= MOST
                    && let Some(i) = self.items.iter().position(|(x, _)| !x.keep)
                {
                    self.items.remove(i);
                }
                let until = until(&d);
                self.items.push((d, until));
            }
            Draw::Erase(id) => self.items.retain(|(x, _)| x.id.as_ref() != Some(&id)),
            Draw::EraseArea(a) => self.items.retain(|(x, _)| {
                let r = covers(&x.shape);
                r[0] > a[0] + a[2] || r[0] + r[2] < a[0] || r[1] > a[1] + a[3] || r[1] + r[3] < a[1]
            }),
            Draw::Clear => self.items.clear(),
        }
    }

    /// Lets go of what is over. True: something went.
    pub fn tidy(&mut self) -> bool {
        let (n, now) = (self.items.len(), Instant::now());
        self.items.retain(|(_, until)| until.is_none_or(|t| t > now));
        self.items.len() != n
    }

    pub fn empty(&self) -> bool {
        self.items.is_empty()
    }

    /// Paint all of it in a window over `screen` (x, y, w, h in pixels).
    pub fn paint(&self, hwnd: HWND, screen: [i32; 4], scale: f32, p: &Palette) {
        let Some(pic) = Picture::new(screen[2], screen[3], scale) else {
            return;
        };
        // Drawings come in pixels of the screen; the picture is drawn in points.
        let at = |q: (f64, f64)| {
            (
                (q.0 as f32 - screen[0] as f32) / scale,
                (q.1 as f32 - screen[1] as f32) / scale,
            )
        };
        let rect = |r: [f64; 4]| {
            let (x, y) = at((r[0], r[1]));
            [x, y, r[2] as f32 / scale, r[3] as f32 / scale]
        };
        let (sw, sh) = (screen[2] as f32 / scale, screen[3] as f32 / scale);
        for (d, _) in &self.items {
            let [r, g, b, a] = d.color.map(u32::from);
            let color = (a << 24) | (r << 16) | (g << 8) | b;
            let soft = ((a / 6) << 24) | (color & 0x00FF_FFFF);
            let w = d.width as f32;
            let tag = |x: f32, y: f32| {
                if d.text.is_empty() {
                    return;
                }
                let (tw, th) = pic.measure(&d.text, 320.0, 13.0, Weight::Bold);
                let (bw, bh) = (tw + 18.0, th + 10.0);
                let (x, y) = (
                    x.clamp(4.0, (sw - bw - 4.0).max(4.0)),
                    y.clamp(4.0, (sh - bh - 4.0).max(4.0)),
                );
                pic.fill([x, y, bw, bh], 8.0, color | 0xFF00_0000);
                pic.text(
                    &d.text,
                    [x + 9.0, y + 5.0, tw + 4.0, th + 2.0],
                    13.0,
                    Weight::Bold,
                    on(color),
                    Lay::Block,
                );
            };
            match &d.shape {
                Shape::Box(q) => {
                    let q = rect(*q);
                    pic.fill(q, 6.0, soft);
                    pic.outline(q, 6.0, color, w);
                    tag(q[0], q[1] - 32.0);
                }
                Shape::Ellipse(q) => {
                    let q = rect(*q);
                    pic.ellipse(q, color, w);
                    tag(q[0] + q[2] / 2.0, q[1] - 32.0);
                }
                Shape::Line(a, b) => pic.lines(&[at(*a), at(*b)], color, w),
                Shape::Arrow { from, to, straight } => {
                    let (a, b) = (at(*from), at(*to));
                    let (dx, dy) = (b.0 - a.0, b.1 - a.1);
                    let long = dx.hypot(dy).max(1.0);
                    let bend = if *straight { 0.0 } else { 0.14 };
                    let mid = ((a.0 + b.0) / 2.0 - dy * bend, (a.1 + b.1) / 2.0 + dx * bend);
                    let (ux, uy) = ((b.0 - mid.0) / (long / 2.0), (b.1 - mid.1) / (long / 2.0));
                    let u = ux.hypot(uy).max(0.01);
                    let (ux, uy) = (ux / u, uy / u);
                    let head = 9.0 + w * 2.0;
                    let neck = (b.0 - ux * head * 0.8, b.1 - uy * head * 0.8);
                    pic.curve(&[a, mid, neck], color, w);
                    pic.polygon(
                        &[
                            b,
                            (b.0 - ux * head - uy * head * 0.55, b.1 - uy * head + ux * head * 0.55),
                            (b.0 - ux * head + uy * head * 0.55, b.1 - uy * head - ux * head * 0.55),
                        ],
                        color,
                    );
                    tag(a.0 - 20.0, a.1 + 6.0);
                }
                Shape::Stroke { points, marker } => {
                    let points: Vec<_> = points.iter().map(|q| at(*q)).collect();
                    if *marker {
                        pic.curve(&points, (color & 0x00FF_FFFF) | 0x5500_0000, w.max(14.0));
                    } else {
                        pic.curve(&points, color, w);
                    }
                }
                Shape::Step(n, q) => {
                    let (x, y) = at(*q);
                    pic.dot(x, y, 14.0, color | 0xFF00_0000);
                    pic.text(
                        &n.to_string(),
                        [x - 14.0, y - 14.0, 28.0, 28.0],
                        14.0,
                        Weight::Bold,
                        on(color),
                        Lay::Center,
                    );
                    tag(x + 20.0, y - 14.0);
                }
                Shape::Label(q) => {
                    let (x, y) = at(*q);
                    tag(x, y);
                }
                Shape::Text(q) => {
                    let (x, y) = at(*q);
                    let (tw, th) = pic.measure(&d.text, 420.0, 15.0, Weight::Bold);
                    pic.text(
                        &d.text,
                        [x, y, tw + 4.0, th + 2.0],
                        15.0,
                        Weight::Bold,
                        color,
                        Lay::Block,
                    );
                }
                Shape::Card(q) => card(&pic, &d.text, Some(at(*q)), 300.0, (sw, sh), p),
                Shape::Answer(q) => card(&pic, &plain(&d.text), q.map(at), 420.0, (sw, sh), p),
                Shape::Here(q) => {
                    let (x, y) = at(*q);
                    pic.ellipse([x - 13.0, y - 13.0, 26.0, 26.0], 0xE6FFFFFF, 4.0);
                    pic.ellipse([x - 13.0, y - 13.0, 26.0, 26.0], p.canopy, 2.0);
                }
            }
        }
        pic.show(hwnd, [screen[0], screen[1]], 255);
    }
}

/// White or black words, whichever can be read on it.
fn on(color: u32) -> u32 {
    let [_, r, g, b] = color.to_be_bytes().map(f32::from);
    if r * 0.299 + g * 0.587 + b * 0.114 > 165.0 {
        0xFF11_1111
    } else {
        0xFFFF_FFFF
    }
}

/// Markdown marks out of the way: this is plain text.
fn plain(text: &str) -> String {
    let line = |l: &str| {
        let t = l.trim_start();
        let t = t.trim_start_matches('#').trim_start();
        let t = t
            .strip_prefix("- ")
            .or(t.strip_prefix("* "))
            .map_or(t.to_string(), |t| format!("\u{2022} {t}"));
        t.replace("**", "").replace('`', "")
    };
    text.lines().map(line).collect::<Vec<_>>().join("\n")
}

fn card(pic: &Picture, text: &str, at: Option<(f32, f32)>, width: f32, screen: (f32, f32), p: &Palette) {
    let (tw, th) = pic.measure(text, width - 32.0, 13.5, Weight::Plain);
    let most = screen.1 * 0.7;
    let (w, h) = ((tw + 34.0).min(width), (th + 26.0).min(most));
    let (x, y) = at.unwrap_or((screen.0 - w - 24.0, 72.0));
    let (x, y) = (
        x.clamp(8.0, (screen.0 - w - 8.0).max(8.0)),
        y.clamp(8.0, (screen.1 - h - 8.0).max(8.0)),
    );
    pic.fill([x - 1.0, y + 2.0, w + 2.0, h + 2.0], 15.0, 0x2200_0000);
    pic.fill([x, y, w, h], 14.0, p.surface);
    pic.outline([x + 0.5, y + 0.5, w - 1.0, h - 1.0], 14.0, p.edge, 1.0);
    pic.text(
        text,
        [x + 16.0, y + 12.0, w - 30.0, h - 22.0],
        13.5,
        Weight::Plain,
        p.ink,
        Lay::Block,
    );
}
