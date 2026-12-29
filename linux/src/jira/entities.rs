use std::sync::LazyLock;

use regex::Regex;

const LATIN: &str = "nbsp iexcl cent pound curren yen brvbar sect uml copy ordf laquo not shy reg macr deg plusmn sup2 sup3 acute micro para middot cedil sup1 ordm raquo frac14 frac12 frac34 iquest Agrave Aacute Acirc Atilde Auml Aring AElig Ccedil Egrave Eacute Ecirc Euml Igrave Iacute Icirc Iuml ETH Ntilde Ograve Oacute Ocirc Otilde Ouml times Oslash Ugrave Uacute Ucirc Uuml Yacute THORN szlig agrave aacute acirc atilde auml aring aelig ccedil egrave eacute ecirc euml igrave iacute icirc iuml eth ntilde ograve oacute ocirc otilde ouml divide oslash ugrave uacute ucirc uuml yacute thorn yuml";

const NAMED: [(&str, u32); 70] = [
    ("amp", 0x26),
    ("lt", 0x3C),
    ("gt", 0x3E),
    ("quot", 0x22),
    ("apos", 0x27),
    ("OElig", 0x152),
    ("oelig", 0x153),
    ("Scaron", 0x160),
    ("scaron", 0x161),
    ("Yuml", 0x178),
    ("fnof", 0x192),
    ("circ", 0x2C6),
    ("tilde", 0x2DC),
    ("alpha", 0x3B1),
    ("beta", 0x3B2),
    ("gamma", 0x3B3),
    ("delta", 0x3B4),
    ("Delta", 0x394),
    ("epsilon", 0x3B5),
    ("lambda", 0x3BB),
    ("mu", 0x3BC),
    ("pi", 0x3C0),
    ("sigma", 0x3C3),
    ("Sigma", 0x3A3),
    ("omega", 0x3C9),
    ("Omega", 0x3A9),
    ("ensp", 0x2002),
    ("emsp", 0x2003),
    ("thinsp", 0x2009),
    ("zwnj", 0x200C),
    ("zwj", 0x200D),
    ("lrm", 0x200E),
    ("rlm", 0x200F),
    ("ndash", 0x2013),
    ("mdash", 0x2014),
    ("lsquo", 0x2018),
    ("rsquo", 0x2019),
    ("sbquo", 0x201A),
    ("ldquo", 0x201C),
    ("rdquo", 0x201D),
    ("bdquo", 0x201E),
    ("dagger", 0x2020),
    ("Dagger", 0x2021),
    ("bull", 0x2022),
    ("hellip", 0x2026),
    ("permil", 0x2030),
    ("prime", 0x2032),
    ("Prime", 0x2033),
    ("lsaquo", 0x2039),
    ("rsaquo", 0x203A),
    ("euro", 0x20AC),
    ("trade", 0x2122),
    ("larr", 0x2190),
    ("uarr", 0x2191),
    ("rarr", 0x2192),
    ("darr", 0x2193),
    ("harr", 0x2194),
    ("rArr", 0x21D2),
    ("hArr", 0x21D4),
    ("part", 0x2202),
    ("sum", 0x2211),
    ("minus", 0x2212),
    ("radic", 0x221A),
    ("infin", 0x221E),
    ("asymp", 0x2248),
    ("ne", 0x2260),
    ("le", 0x2264),
    ("ge", 0x2265),
    ("check", 0x2713),
    ("loz", 0x25CA),
];

const WINDOWS_1252: [u32; 32] = [
    0x20AC, 0x81, 0x201A, 0x192, 0x201E, 0x2026, 0x2020, 0x2021, 0x2C6, 0x2030, 0x160, 0x2039, 0x152, 0x8D, 0x17D, 0x8F, 0x90, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, 0x2DC, 0x2122, 0x161, 0x203A, 0x153, 0x9D, 0x17E, 0x178,
];

pub(crate) fn decode_entities(text: &str) -> String {
    static ENTITY: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"&(?:#([0-9]+)|#[xX]([0-9a-fA-F]+)|([A-Za-z][A-Za-z0-9]*));").expect("entity regex"));
    ENTITY
        .replace_all(text, |c: &regex::Captures| {
            let decoded = match (c.get(1), c.get(2), c.get(3)) {
                (Some(decimal), _, _) => Some(numeric(decimal.as_str().parse().unwrap_or(u32::MAX))),
                (_, Some(hex), _) => Some(numeric(u32::from_str_radix(hex.as_str(), 16).unwrap_or(u32::MAX))),
                (_, _, Some(name)) => named(name.as_str()),
                _ => None,
            };
            decoded.map(String::from).unwrap_or_else(|| c[0].to_string())
        })
        .into_owned()
}

fn numeric(code: u32) -> char {
    let code = match code {
        0x80..=0x9F => WINDOWS_1252[(code - 0x80) as usize],
        _ => code,
    };
    match char::from_u32(code).filter(|c| *c != '\0') {
        Some(c) if c.is_control() && !matches!(c, '\t' | '\n') => ' ',
        Some(c) => c,
        None => '\u{FFFD}',
    }
}

fn named(name: &str) -> Option<char> {
    let latin = || LATIN.split(' ').position(|n| n == name).map(|i| 0xA0 + i as u32);
    NAMED.iter().find(|(n, _)| *n == name).map(|(_, code)| *code).or_else(latin).and_then(char::from_u32)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decodes_names_and_codes_once() {
        for (html, expected) in [
            ("it&#8217;s caf&eacute;", "it’s café"),
            ("&#x2014;&#X2014;&mdash;", "———"),
            ("&lt;div&gt;", "<div>"),
            ("&amp;lt; &amp;amp;", "&lt; &amp;"),
            ("&#146;&#133;", "’…"),
            ("&yuml;&nbsp;&divide;&Eacute;", "ÿ\u{A0}÷É"),
            ("&Agrave;&agrave;&rarr;&euro;&trade;", "Àà→€™"),
            ("&unknown; a & b &amp", "&unknown; a & b &amp"),
            ("&#0;&#xD800;&#99999999999;", "\u{FFFD}\u{FFFD}\u{FFFD}"),
            ("a&#2;b&#1;c", "a b c"),
        ] {
            assert_eq!(decode_entities(html), expected, "{html}");
        }
        assert_eq!(LATIN.split(' ').count(), 96);
    }
}
