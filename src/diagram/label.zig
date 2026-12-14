//! A measured Mermaid label: the CSS px box the document's shaper returns, shared by the
//! flowchart, sequence and pie scenes.
pub const LabelBox = struct { width: f64 = 0, height: f64 = 0, lines: u16 = 0 };
