//! Drawing on the user's screen: the engine's draw lines to shapes in global
//! points. Nothing here posts input. The canvas (`windows/src/app/ink.rs`)
//! paints them over everything and lets every click through.
//!
//! The lines are the `x-draw` part of protocol/handsfree-protocol.v1.json.

use crate::lines::unquote;
use crate::plan::Mapping;
use crate::protocol::AxElement;

pub type Point = (f64, f64);

#[derive(Debug, Clone, PartialEq)]
pub enum Shape {
    /// x, y, w, h.
    Box([f64; 4]),
    Ellipse([f64; 4]),
    Line(Point, Point),
    Arrow {
        from: Point,
        to: Point,
        straight: bool,
    },
    /// Ink through these points; a marker is broad and see-through.
    Stroke {
        points: Vec<Point>,
        marker: bool,
    },
    Step(u8, Point),
    Label(Point),
    Card(Point),
    Text(Point),
    /// The written answer; None: where there is room.
    Answer(Option<Point>),
    /// "Here": a ring that goes away by itself.
    Here(Point),
}

#[derive(Debug, Clone, PartialEq)]
pub struct Drawing {
    pub id: Option<String>,
    pub shape: Shape,
    pub text: String,
    pub color: [u8; 4],
    pub width: f64,
    /// Stays until it is erased, cleared or dismissed.
    pub keep: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Draw {
    Put(Drawing),
    Erase(String),
    EraseArea([f64; 4]),
    Clear,
}

/// Where drawings are painted.
pub trait Canvas {
    fn draw(&mut self, what: Draw) -> Result<(), String>;
    /// Take everything away; the ids of what was there.
    fn clear(&mut self) -> Vec<String>;
}

/// At most this many `keep` drawings, as the protocol says.
pub const MOST_KEPT: usize = 8;
pub const MOST: usize = 24;

const COLORS: [(&str, [u8; 3]); 17] = [
    ("red", [0xE3, 0x36, 0x5A]),
    ("orange", [0xF2, 0x7A, 0x1A]),
    ("yellow", [0xF2, 0xC2, 0x00]),
    ("green", [0x1F, 0xA9, 0x71]),
    ("mint", [0x3E, 0xC9, 0xA7]),
    ("teal", [0x2F, 0xA7, 0x9B]),
    ("cyan", [0x22, 0xB8, 0xD6]),
    ("blue", [0x3B, 0x7D, 0xED]),
    ("indigo", [0x5B, 0x5F, 0xE0]),
    ("purple", [0x7E, 0x5B, 0xEF]),
    ("pink", [0xD9, 0x57, 0x8A]),
    ("brown", [0x9A, 0x6B, 0x43]),
    ("gray", [0x8C, 0x8C, 0x8C]),
    ("grey", [0x8C, 0x8C, 0x8C]),
    ("white", [0xFF, 0xFF, 0xFF]),
    ("black", [0x11, 0x11, 0x11]),
    ("accent", [0x3B, 0x7D, 0xED]),
];

fn color(s: &str) -> Option<[u8; 4]> {
    if let Some(hex) = s.strip_prefix('#') {
        if !hex.is_ascii() || !matches!(hex.len(), 6 | 8) {
            return None;
        }
        let n = |i: usize| u8::from_str_radix(&hex[i..i + 2], 16).ok();
        return Some([n(0)?, n(2)?, n(4)?, if hex.len() == 8 { n(6)? } else { 255 }]);
    }
    let s = s.to_ascii_lowercase();
    COLORS
        .iter()
        .find(|(name, _)| *name == s)
        .map(|(_, c)| [c[0], c[1], c[2], 255])
}

fn id(s: &str) -> Option<String> {
    let s = s.strip_prefix('@')?;
    let ok = (1..=24).contains(&s.len()) && s.bytes().all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b));
    ok.then(|| s.to_string())
}

/// The line without its quoted text, and that text.
fn split_text(line: &str) -> Result<(String, String), String> {
    let Some(start) = line.find('"') else {
        return Ok((line.to_string(), String::new()));
    };
    let mut escaped = false;
    let end = line[start + 1..]
        .char_indices()
        .find(|(_, c)| match (escaped, c) {
            (true, _) => {
                escaped = false;
                false
            }
            (_, '\\') => {
                escaped = true;
                false
            }
            (_, c) => *c == '"',
        })
        .map(|(i, _)| start + 1 + i)
        .ok_or("bad_command: the text has no closing quote")?;
    let text = unquote(&line[start..=end]).map_err(|e| format!("bad_command: {e}"))?;
    Ok((format!("{} {}", &line[..start], &line[end + 1..]), text))
}

const VERBS: [&str; 18] = [
    "box",
    "highlight",
    "circle",
    "ellipse",
    "line",
    "arrow",
    "stroke",
    "step",
    "label",
    "card",
    "text",
    "pen",
    "marker",
    "erase",
    "clear",
    "answer",
    "point",
    "rect",
];

/// Is this a line that draws?
pub fn is_draw(line: &str) -> bool {
    let word = line.split_whitespace().next().unwrap_or_default().to_ascii_lowercase();
    VERBS.contains(&word.as_str())
}

/// One draw line. `element`: the entry `#N` names, in frame pixels.
pub fn parse(line: &str, map: &Mapping, element: &dyn Fn(u32) -> Option<AxElement>) -> Result<Draw, String> {
    let bad = |why: &str| format!("bad_command: {why}");
    let (rest, text) = split_text(line.trim())?;
    let mut words = rest.split_whitespace();
    let verb = words.next().unwrap_or_default().to_ascii_lowercase();
    let mut d = Drawing {
        id: None,
        shape: Shape::Here((0.0, 0.0)),
        text,
        color: [0x3B, 0x7D, 0xED, 255],
        width: 3.0,
        keep: false,
    };
    let (mut nums, mut target, mut straight): (Vec<f64>, Option<AxElement>, bool) = (Vec::new(), None, false);
    for w in words {
        let low = w.to_ascii_lowercase();
        if let Ok(n) = w.parse::<f64>()
            && n.is_finite()
        {
            nums.push(n);
        } else if let Some(n) = w
            .strip_prefix('#')
            .and_then(|n| n.parse::<u32>().ok())
            .filter(|_| target.is_none() && nums.len() < 2)
        {
            target = Some(element(n).ok_or("stale_target")?);
        } else if w.starts_with('@') {
            d.id = Some(id(w).ok_or_else(|| bad("an id is 1 to 24 letters, digits, _ or -"))?);
        } else if let Some(c) = low.strip_prefix("color=").or(Some(&low)).and_then(color) {
            d.color = c;
        } else if low == "keep" {
            d.keep = true;
        } else if low == "straight" {
            straight = true;
        } else if let Some(n) = low.strip_prefix("width=") {
            let n: f64 = n.parse().map_err(|_| bad("width is a number"))?;
            d.width = n.clamp(1.0, 24.0);
        } else if low.starts_with("icon=") || low.starts_with("speed=") {
            // Icons are Apple's, and ink appears at once here.
        } else {
            return Err(bad(&format!("unknown draw option {w}")));
        }
    }
    if nums.iter().any(|n| n.abs() > 100_000.0) {
        return Err(bad("a point is off the screen"));
    }
    let at = |x: f64, y: f64| -> Point {
        (
            map.region[0] + x * map.region[2] / map.frame[0] as f64,
            map.region[1] + y * map.region[3] / map.frame[1] as f64,
        )
    };
    let k = map.region[2] / map.frame[0] as f64;
    let rect = |x: f64, y: f64, w: f64, h: f64| {
        let (x, y) = at(x, y);
        [x, y, w * k, h * k]
    };
    // A little room around an element.
    let around = target
        .as_ref()
        .map(|e| rect(e.x as f64 - 4.0, e.y as f64 - 4.0, e.w as f64 + 8.0, e.h as f64 + 8.0));
    let need = |n: usize| {
        if nums.len() == n {
            Ok(())
        } else {
            Err(bad(&format!("{verb} takes {n} numbers")))
        }
    };
    let words_at = |nums: &[f64]| -> Result<Point, String> {
        match (around, nums) {
            (Some(r), []) => Ok((r[0] + r[2] + 8.0, r[1])),
            (None, [x, y]) => Ok(at(*x, *y)),
            _ => Err(bad("say where: X Y or #N")),
        }
    };
    d.shape = match verb.as_str() {
        "box" | "highlight" | "rect" => Shape::Box(match around {
            Some(r) => r,
            None => {
                need(4)?;
                rect(nums[0], nums[1], nums[2], nums[3])
            }
        }),
        "circle" => Shape::Ellipse(match around {
            Some(r) => r,
            None => {
                need(3)?;
                rect(nums[0] - nums[2], nums[1] - nums[2], nums[2] * 2.0, nums[2] * 2.0)
            }
        }),
        "ellipse" => Shape::Ellipse(match around {
            Some(r) => r,
            None => {
                need(4)?;
                rect(nums[0], nums[1], nums[2], nums[3])
            }
        }),
        "line" => {
            need(4)?;
            Shape::Line(at(nums[0], nums[1]), at(nums[2], nums[3]))
        }
        "arrow" => match around {
            // From the lower left, where it rarely covers what it points at.
            Some(r) => Shape::Arrow {
                from: (r[0] - 70.0, r[1] + r[3] + 60.0),
                to: (r[0], r[1] + r[3]),
                straight,
            },
            None => {
                need(4)?;
                Shape::Arrow {
                    from: at(nums[0], nums[1]),
                    to: at(nums[2], nums[3]),
                    straight,
                }
            }
        },
        "stroke" => {
            if nums.len() % 2 != 0 || !(4..=96).contains(&nums.len()) {
                return Err(bad("stroke takes 2 to 48 points"));
            }
            Shape::Stroke {
                points: nums.chunks(2).map(|p| at(p[0], p[1])).collect(),
                marker: false,
            }
        }
        "pen" | "marker" => {
            if nums.len() % 2 != 0 || !(4..=130).contains(&nums.len()) {
                return Err(bad("ink takes a start and 1 to 64 moves"));
            }
            let (mut x, mut y) = (0.0, 0.0);
            let points = nums
                .chunks(2)
                .map(|p| {
                    x += p[0];
                    y += p[1];
                    at(x, y)
                })
                .collect();
            Shape::Stroke {
                points,
                marker: verb == "marker",
            }
        }
        "step" => {
            let n = nums.first().copied().unwrap_or(0.0);
            if !(1.0..=99.0).contains(&n) {
                return Err(bad("step takes a number from 1 to 99"));
            }
            let place = match (around, &nums[1..]) {
                (Some(r), []) => (r[0], r[1]),
                (None, [x, y]) => at(*x, *y),
                _ => return Err(bad("say where: X Y or #N")),
            };
            Shape::Step(n as u8, place)
        }
        "label" => Shape::Label(words_at(&nums)?),
        "card" => Shape::Card(words_at(&nums)?),
        "text" => Shape::Text(words_at(&nums)?),
        "answer" => Shape::Answer(match (around, nums.len()) {
            (None, 0) => None,
            _ => Some(words_at(&nums)?),
        }),
        "point" => match around {
            Some(r) => Shape::Here((r[0] + r[2] / 2.0, r[1] + r[3] / 2.0)),
            None => {
                need(2)?;
                Shape::Here(at(nums[0], nums[1]))
            }
        },
        "clear" => return Ok(Draw::Clear),
        "erase" => {
            return match (d.id, nums.len()) {
                (Some(id), 0) => Ok(Draw::Erase(id)),
                (None, 4) => Ok(Draw::EraseArea(rect(nums[0], nums[1], nums[2], nums[3]))),
                _ => Err(bad("erase takes @id or X Y W H")),
            };
        }
        _ => return Err(bad("not a draw line")),
    };
    let most = match d.shape {
        Shape::Answer(_) => 4000,
        Shape::Card(_) => 600,
        _ => 120,
    };
    if d.text.chars().count() > most {
        return Err(bad(&format!("the text is longer than {most} characters")));
    }
    let needs_text = matches!(
        d.shape,
        Shape::Label(_) | Shape::Card(_) | Shape::Text(_) | Shape::Answer(_)
    );
    if needs_text && d.text.trim().is_empty() {
        return Err(bad("the text is missing"));
    }
    Ok(Draw::Put(d))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A frame at half the size of the screen, which starts at 100, 0.
    fn map() -> Mapping {
        Mapping {
            region: [100.0, 0.0, 2000.0, 1000.0],
            frame: [1000, 500],
        }
    }

    fn put(line: &str) -> Drawing {
        let el = |n| {
            (n == 3).then(|| AxElement {
                x: 10,
                y: 20,
                w: 30,
                h: 10,
                ..Default::default()
            })
        };
        match parse(line, &map(), &el).unwrap_or_else(|e| panic!("{line}: {e}")) {
            Draw::Put(d) => d,
            other => panic!("{line}: {other:?}"),
        }
    }

    #[test]
    fn shapes_land_in_screen_points() {
        assert_eq!(put("box 10 20 30 40").shape, Shape::Box([120.0, 40.0, 60.0, 80.0]));
        assert_eq!(put("highlight #3").shape, Shape::Box([112.0, 32.0, 76.0, 36.0]));
        assert_eq!(put("circle 10 10 5").shape, Shape::Ellipse([110.0, 10.0, 20.0, 20.0]));
        assert_eq!(put("point 50 50").shape, Shape::Here((200.0, 100.0)));
        assert_eq!(
            put("pen 10 10 5 0 0 5").shape,
            Shape::Stroke {
                points: vec![(120.0, 20.0), (130.0, 20.0), (130.0, 30.0)],
                marker: false
            }
        );
        assert_eq!(put("step 2 10 10 \"Then this\"").shape, Shape::Step(2, (120.0, 20.0)));
        assert_eq!(put(r##"answer "# Hi\nthere""##).shape, Shape::Answer(None));
    }

    #[test]
    fn options_and_text_come_in_any_order() {
        let d = put(r#"arrow 1 2 3 4 "click \"OK\" 5 @no" @save color=red keep width=6 straight"#);
        assert_eq!(d.text, "click \"OK\" 5 @no");
        assert_eq!((d.id.as_deref(), d.keep, d.width), (Some("save"), true, 6.0));
        assert_eq!(d.color, [0xE3, 0x36, 0x5A, 255]);
        assert!(matches!(d.shape, Shape::Arrow { straight: true, .. }));
        assert_eq!(put("box 1 2 3 4 #11223344").color, [0x11, 0x22, 0x33, 0x44]);
        assert_eq!(put("box 1 2 3 4 green icon=star speed=fast").color[1], 0xA9);
    }

    #[test]
    fn a_line_that_cannot_be_drawn_says_why() {
        let none = |_| None;
        for (line, why) in [
            ("box 1 2 3", "takes 4 numbers"),
            ("box #9", "stale_target"),
            ("label 1 2", "text is missing"),
            ("step 0 1 2", "from 1 to 99"),
            ("box 1 2 3 4 @bad!id", "an id is"),
            ("label 1 2 \"open", "closing quote"),
            ("box 1 2 3 4 sideways", "unknown draw option"),
            ("line 1 2 3 1e9", "off the screen"),
        ] {
            let e = parse(line, &map(), &none).unwrap_err();
            assert!(e.contains(why), "{line}: {e}");
        }
        assert!(parse(&format!("label 1 2 \"{}\"", "x".repeat(121)), &map(), &none).is_err());
        assert_eq!(parse("clear", &map(), &none), Ok(Draw::Clear));
        assert_eq!(parse("erase @a", &map(), &none), Ok(Draw::Erase("a".into())));
    }

    #[test]
    fn acting_lines_are_not_drawings() {
        assert!(is_draw("arrow 1 2 3 4") && is_draw("  clear"));
        for line in ["click 1 2", "type \"box 1 2 3 4\"", "say \"x\"", "press enter", ""] {
            assert!(!is_draw(line), "{line}");
        }
    }
}
