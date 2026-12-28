//! Painting with GDI+ into see-through windows: smooth edges on any
//! background, and nothing needed that Windows does not have.

// GDI+ has a status called Ok.
use std::result::Result::Ok;

use std::cell::Cell;

use windows::Win32::Foundation::{COLORREF, HWND, POINT, SIZE};
use windows::Win32::Graphics::Gdi::{
    AC_SRC_ALPHA, AC_SRC_OVER, BI_RGB, BITMAPINFO, BITMAPINFOHEADER, BLENDFUNCTION, CreateCompatibleDC,
    CreateDIBSection, DIB_RGB_COLORS, DeleteDC, DeleteObject, HBITMAP, HDC, HGDIOBJ, SelectObject,
};
use windows::Win32::Graphics::GdiPlus::*;
use windows::Win32::UI::WindowsAndMessaging::{HICON, ULW_ALPHA, UpdateLayeredWindow};
use windows::core::HSTRING;

use super::look::{Color, Icon, Rect};

/// GDI+ for this process, until it ends.
pub fn start() -> Result<(), String> {
    let input = GdiplusStartupInput {
        GdiplusVersion: 1,
        ..Default::default()
    };
    let mut token = 0usize;
    // SAFETY: valid pointers; the token is not needed, as it runs until the process ends.
    let status = unsafe { GdiplusStartup(&mut token, &input, std::ptr::null_mut()) };
    if status == Status(0) {
        Ok(())
    } else {
        Err(format!("GDI+: {status:?}"))
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Weight {
    Plain,
    Bold,
}

/// One line in the middle of the height, from the left or centered; or as
/// many lines as fit, from the top.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Lay {
    Line,
    Center,
    Block,
}

/// A picture with see-through parts, `scale` pixels to the point.
pub struct Picture {
    dc: HDC,
    bitmap: HBITMAP,
    old: HGDIOBJ,
    image: *mut GpBitmap,
    g: *mut GpGraphics,
    pub w: i32,
    pub h: i32,
    scale: f32,
}

// Failures of single GDI+ calls leave out what they would have drawn.
impl Picture {
    pub fn new(w: i32, h: i32, scale: f32) -> Option<Picture> {
        let (w, h) = (w.max(1), h.max(1));
        let info = BITMAPINFO {
            bmiHeader: BITMAPINFOHEADER {
                biSize: size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: w,
                biHeight: -h, // from the top
                biPlanes: 1,
                biBitCount: 32,
                biCompression: BI_RGB.0,
                ..Default::default()
            },
            ..Default::default()
        };
        // SAFETY: the bitmap's bits live as long as the bitmap; everything is
        // released in `drop`, the GDI+ objects first.
        unsafe {
            let dc = CreateCompatibleDC(None);
            let mut bits = std::ptr::null_mut();
            let Ok(bitmap) = CreateDIBSection(Some(dc), &info, DIB_RGB_COLORS, &mut bits, None, 0) else {
                let _ = DeleteDC(dc);
                return None;
            };
            let old = SelectObject(dc, bitmap.into());
            let mut image = std::ptr::null_mut();
            const PARGB: i32 = 0x000E_200B; // PixelFormat32bppPARGB
            GdipCreateBitmapFromScan0(w, h, w * 4, PARGB, Some(bits as *const u8), &mut image);
            let mut g = std::ptr::null_mut();
            GdipGetImageGraphicsContext(image as *mut GpImage, &mut g);
            GdipSetSmoothingMode(g, SmoothingModeAntiAlias);
            GdipSetTextRenderingHint(g, TextRenderingHintAntiAliasGridFit);
            GdipSetPixelOffsetMode(g, PixelOffsetModeHalf);
            Some(Picture {
                dc,
                bitmap,
                old,
                image,
                g,
                w,
                h,
                scale,
            })
        }
    }

    fn brush<R>(&self, color: Color, f: impl FnOnce(*mut GpBrush) -> R) -> R {
        // SAFETY: made, used and deleted here.
        unsafe {
            let mut b = std::ptr::null_mut();
            GdipCreateSolidFill(color, &mut b);
            let out = f(b as *mut GpBrush);
            GdipDeleteBrush(b as *mut GpBrush);
            out
        }
    }

    fn pen<R>(&self, color: Color, width: f32, f: impl FnOnce(*mut GpPen) -> R) -> R {
        // SAFETY: as above.
        unsafe {
            let mut p = std::ptr::null_mut();
            GdipCreatePen1(color, width * self.scale, UnitPixel, &mut p);
            GdipSetPenStartCap(p, LineCapRound);
            GdipSetPenEndCap(p, LineCapRound);
            GdipSetPenLineJoin(p, LineJoinRound);
            let out = f(p);
            GdipDeletePen(p);
            out
        }
    }

    fn rounded<R>(&self, r: Rect, radius: f32, f: impl FnOnce(*mut GpPath) -> R) -> R {
        let [x, y, w, h] = r.map(|v| v * self.scale);
        let d = (radius * 2.0 * self.scale).min(w).min(h).max(0.1);
        // SAFETY: as above.
        unsafe {
            let mut p = std::ptr::null_mut();
            GdipCreatePath(FillModeAlternate, &mut p);
            GdipAddPathArc(p, x, y, d, d, 180.0, 90.0);
            GdipAddPathArc(p, x + w - d, y, d, d, 270.0, 90.0);
            GdipAddPathArc(p, x + w - d, y + h - d, d, d, 0.0, 90.0);
            GdipAddPathArc(p, x, y + h - d, d, d, 90.0, 90.0);
            GdipClosePathFigure(p);
            let out = f(p);
            GdipDeletePath(p);
            out
        }
    }

    pub fn fill(&self, r: Rect, radius: f32, color: Color) {
        // SAFETY: live objects of this picture.
        self.rounded(r, radius, |p| {
            self.brush(color, |b| unsafe { GdipFillPath(self.g, b, p) })
        });
    }

    pub fn outline(&self, r: Rect, radius: f32, color: Color, width: f32) {
        // SAFETY: as above.
        self.rounded(r, radius, |p| {
            self.pen(color, width, |pen| unsafe { GdipDrawPath(self.g, pen, p) })
        });
    }

    pub fn ellipse(&self, r: Rect, color: Color, width: f32) {
        let [x, y, w, h] = r.map(|v| v * self.scale);
        // SAFETY: as above.
        self.pen(color, width, |p| unsafe { GdipDrawEllipse(self.g, p, x, y, w, h) });
    }

    pub fn dot(&self, cx: f32, cy: f32, radius: f32, color: Color) {
        self.fill([cx - radius, cy - radius, radius * 2.0, radius * 2.0], radius, color);
    }

    fn points(&self, points: &[(f32, f32)]) -> Vec<PointF> {
        let at = |(x, y): &(f32, f32)| PointF {
            X: x * self.scale,
            Y: y * self.scale,
        };
        points.iter().map(at).collect()
    }

    pub fn lines(&self, points: &[(f32, f32)], color: Color, width: f32) {
        let p = self.points(points);
        // SAFETY: the points outlive the call.
        self.pen(color, width, |pen| unsafe {
            GdipDrawLines(self.g, pen, p.as_ptr(), p.len() as i32)
        });
    }

    /// Smooth through all of them.
    pub fn curve(&self, points: &[(f32, f32)], color: Color, width: f32) {
        if points.len() < 3 {
            return self.lines(points, color, width);
        }
        let p = self.points(points);
        // SAFETY: as above.
        self.pen(color, width, |pen| unsafe {
            GdipDrawCurve(self.g, pen, p.as_ptr(), p.len() as i32)
        });
    }

    pub fn polygon(&self, points: &[(f32, f32)], color: Color) {
        let p = self.points(points);
        // SAFETY: as above.
        self.brush(color, |b| unsafe {
            GdipFillPolygon(self.g, b, p.as_ptr(), p.len() as i32, FillModeAlternate)
        });
    }

    fn with_font<R>(&self, size: f32, weight: Weight, f: impl FnOnce(*mut GpFont) -> R) -> R {
        thread_local!(static FAMILY: Cell<*mut GpFontFamily> = const { Cell::new(std::ptr::null_mut()) });
        // SAFETY: the family is made once for this thread and kept; the font is deleted here.
        unsafe {
            let mut family = FAMILY.get();
            if family.is_null() {
                for name in ["Segoe UI Variable Text", "Segoe UI", "Tahoma"] {
                    let ok = GdipCreateFontFamilyFromName(&HSTRING::from(name), std::ptr::null_mut(), &mut family);
                    if ok == Status(0) && !family.is_null() {
                        break;
                    }
                }
                if family.is_null() {
                    GdipGetGenericFontFamilySansSerif(&mut family);
                }
                FAMILY.set(family);
            }
            let style = if weight == Weight::Bold {
                FontStyleBold.0
            } else {
                FontStyleRegular.0
            };
            let mut font = std::ptr::null_mut();
            GdipCreateFont(family, size * self.scale, style, UnitPixel, &mut font);
            let out = f(font);
            GdipDeleteFont(font);
            out
        }
    }

    fn with_format<R>(&self, lay: Lay, f: impl FnOnce(*mut GpStringFormat) -> R) -> R {
        // SAFETY: made, used and deleted here.
        unsafe {
            let mut s = std::ptr::null_mut();
            GdipCreateStringFormat(0, 0, &mut s);
            if lay != Lay::Block {
                GdipSetStringFormatFlags(s, StringFormatFlagsNoWrap.0);
                GdipSetStringFormatLineAlign(s, StringAlignmentCenter);
            }
            GdipSetStringFormatTrimming(s, StringTrimmingEllipsisCharacter);
            if lay == Lay::Center {
                GdipSetStringFormatAlign(s, StringAlignmentCenter);
            }
            let out = f(s);
            GdipDeleteStringFormat(s);
            out
        }
    }

    /// Words in `r`.
    pub fn text(&self, text: &str, r: Rect, size: f32, weight: Weight, color: Color, lay: Lay) {
        let words = HSTRING::from(text);
        let [x, y, w, h] = r.map(|v| v * self.scale);
        let area = RectF {
            X: x,
            Y: y,
            Width: w,
            Height: h,
        };
        self.with_font(size, weight, |font| {
            self.with_format(lay, |format| {
                // SAFETY: the words and the rectangle outlive the call.
                self.brush(color, |b| unsafe {
                    GdipDrawString(self.g, &words, words.len() as i32, font, &area, format, b)
                })
            })
        });
    }

    /// How large the words are in lines this wide, in points.
    pub fn measure(&self, text: &str, width: f32, size: f32, weight: Weight) -> (f32, f32) {
        let words = HSTRING::from(text);
        let area = RectF {
            X: 0.0,
            Y: 0.0,
            Width: width * self.scale,
            Height: 100_000.0,
        };
        let mut out = RectF::default();
        self.with_font(size, weight, |font| {
            self.with_format(Lay::Block, |format| {
                let (mut n, mut lines) = (0, 0);
                // SAFETY: as above; the out values are this function's.
                unsafe {
                    GdipMeasureString(
                        self.g,
                        &words,
                        words.len() as i32,
                        font,
                        &area,
                        format,
                        &mut out,
                        &mut n,
                        &mut lines,
                    )
                };
            });
        });
        (out.Width.ceil() / self.scale, out.Height.ceil() / self.scale)
    }

    /// As much of one line as fits in `room`, and how wide that is.
    pub fn fit(&self, text: &str, room: f32, size: f32, weight: Weight) -> (String, f32) {
        let line: String = text.split_whitespace().collect::<Vec<_>>().join(" ");
        let wide = |s: &str| self.measure(s, 4000.0, size, weight).0;
        let whole = wide(&line);
        if whole <= room {
            return (line, whole);
        }
        let chars: Vec<char> = line.chars().take(200).collect();
        let cut = |n: usize| format!("{}\u{2026}", chars[..n].iter().collect::<String>().trim_end());
        let (mut fits, mut over) = (0, chars.len());
        while over - fits > 1 {
            let n = (fits + over) / 2;
            if wide(&cut(n)) <= room { fits = n } else { over = n }
        }
        let line = cut(fits);
        let w = wide(&line);
        (line, w)
    }

    /// An icon in the middle of `r`, drawn as on Home.
    pub fn icon(&self, icon: Icon, r: Rect, color: Color) {
        let k = r[2] / 24.0;
        let at = |x: f32, y: f32| {
            (
                r[0] + r[2] / 2.0 + (x - 10.0) * k * 0.72,
                r[1] + r[3] / 2.0 + (y - 10.0) * k * 0.72,
            )
        };
        let w = 1.6 * k;
        let square = |x: f32, y: f32, a: f32, b: f32| {
            let (x0, y0) = at(x, y);
            [x0, y0, a * k * 0.72, b * k * 0.72]
        };
        match icon {
            Icon::Stop => self.fill(square(4.5, 4.5, 11.0, 11.0), 1.1 * k, color),
            Icon::Mic | Icon::MicOff => {
                self.fill(square(7.0, 1.5, 6.0, 11.0), 2.2 * k, color);
                let arc: Vec<_> = (0..=12)
                    .map(|i| {
                        let a = std::f32::consts::PI * i as f32 / 12.0;
                        at(10.0 + 6.4 * a.cos(), 9.6 + 6.0 * a.sin())
                    })
                    .collect();
                self.curve(&arc, color, w);
                self.lines(&[at(10.0, 15.8), at(10.0, 18.6)], color, w);
                if icon == Icon::MicOff {
                    self.lines(&[at(2.5, 2.5), at(17.5, 17.5)], color, w * 1.3);
                }
            }
            Icon::Up => {
                self.lines(&[at(10.0, 17.0), at(10.0, 3.5)], color, w * 1.2);
                self.lines(&[at(4.5, 9.0), at(10.0, 3.5), at(15.5, 9.0)], color, w * 1.2);
            }
            Icon::House => {
                self.polygon(
                    &[
                        at(10.0, 2.0),
                        at(18.5, 10.0),
                        at(16.0, 10.0),
                        at(16.0, 17.5),
                        at(12.0, 17.5),
                        at(12.0, 12.5),
                        at(8.0, 12.5),
                        at(8.0, 17.5),
                        at(4.0, 17.5),
                        at(4.0, 10.0),
                        at(1.5, 10.0),
                    ],
                    color,
                );
            }
            Icon::Check => self.lines(&[at(3.5, 10.5), at(8.0, 15.0), at(16.5, 5.0)], color, w * 1.3),
            Icon::Cross => {
                self.lines(&[at(4.5, 4.5), at(15.5, 15.5)], color, w * 1.2);
                self.lines(&[at(15.5, 4.5), at(4.5, 15.5)], color, w * 1.2);
            }
        }
    }

    /// The mark of the app: three bars of sound in a circle.
    pub fn mark(&self, r: Rect, back: Color, front: Color) {
        let s = r[2];
        self.fill(r, s / 2.0, back);
        for (i, h) in [0.30f32, 0.54, 0.38].into_iter().enumerate() {
            let x = r[0] + s * (0.5 + (i as f32 - 1.0) * 0.2);
            self.lines(
                &[(x, r[1] + s * (0.5 - h / 2.0)), (x, r[1] + s * (0.5 + h / 2.0))],
                front,
                s * 0.1,
            );
        }
    }

    /// As an icon for the tray. The caller destroys it.
    pub fn to_icon(&self) -> HICON {
        let mut icon = HICON::default();
        // SAFETY: a live bitmap and an out pointer.
        unsafe {
            GdipFlush(self.g, FlushIntentionSync);
            GdipCreateHICONFromBitmap(self.image, &mut icon)
        };
        icon
    }

    /// Put it on the screen as the whole of a layered window. `alpha`: how solid, to 255.
    pub fn show(&self, hwnd: HWND, at: [i32; 2], alpha: u8) {
        let size = SIZE { cx: self.w, cy: self.h };
        let to = POINT { x: at[0], y: at[1] };
        let blend = BLENDFUNCTION {
            BlendOp: AC_SRC_OVER as u8,
            BlendFlags: 0,
            SourceConstantAlpha: alpha,
            AlphaFormat: AC_SRC_ALPHA as u8,
        };
        // SAFETY: a window of this thread and this picture's DC.
        unsafe {
            GdipFlush(self.g, FlushIntentionSync);
            let _ = UpdateLayeredWindow(
                hwnd,
                None,
                Some(&to),
                Some(&size),
                Some(self.dc),
                Some(&POINT::default()),
                COLORREF(0),
                Some(&blend),
                ULW_ALPHA,
            );
        }
    }
}

impl Drop for Picture {
    fn drop(&mut self) {
        // SAFETY: each is this picture's, released once and in this order.
        unsafe {
            GdipDeleteGraphics(self.g);
            GdipDisposeImage(self.image as *mut GpImage);
            SelectObject(self.dc, self.old);
            let _ = DeleteObject(self.bitmap.into());
            let _ = DeleteDC(self.dc);
        }
    }
}
