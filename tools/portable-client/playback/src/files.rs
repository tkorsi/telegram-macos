use crate::{audio::Audio, boxes, store::Store};
use symphonia::core::{
    formats::{FormatReader, well_known::FORMAT_ID_ISOMP4},
    meta::{MetadataRevision, RawValue, well_known::METADATA_ID_ID3V1},
};

const MAX_FILE: u64 = 4 << 30;
const MAX_TEXT: usize = 1 << 10;
const MAX_SECONDS: f64 = 7. * 86_400.;

pub fn inspect(request: &[u8]) -> Option<Vec<u8>> {
    let (question, store) = request_of(request)?;
    let answer = match question {
        1 => song(&store),
        2 => cover(&store),
        _ => return None,
    };
    let missing = store.missing().map(|missing| [&[0], &missing.offset.to_be_bytes()[..]].concat());
    missing.or(answer)
}

fn request_of(request: &[u8]) -> Option<(u8, Store)> {
    let (&question, rest) = request.split_first()?;
    let (size, rest) = rest.split_first_chunk()?;
    let (count, mut rest) = rest.split_first_chunk()?;
    let size = u64::from_be_bytes(*size);
    if !(1..=MAX_FILE).contains(&size) {
        return None;
    }
    let store = Store::new(size);
    for _ in 0..u32::from_be_bytes(*count) {
        let (offset, tail) = rest.split_first_chunk()?;
        let (length, tail) = tail.split_first_chunk()?;
        let (part, tail) = tail.split_at_checked(u32::from_be_bytes(*length) as usize)?;
        if !store.provide(u64::from_be_bytes(*offset), part) {
            return None;
        }
        rest = tail;
    }
    rest.is_empty().then_some((question, store))
}

fn put(out: &mut Vec<u8>, bytes: &[u8]) {
    out.extend_from_slice(&(bytes.len() as u32).to_be_bytes());
    out.extend_from_slice(bytes);
}

fn open(store: &Store) -> Option<Box<dyn FormatReader>> {
    let is_movie = store.range(4, 4)? == b"ftyp";
    if is_movie && !boxes::fits(store, &mut Default::default()) {
        return None;
    }
    let (_, reader) = Audio::probe(store)?;
    (is_movie || reader.format_info().format != FORMAT_ID_ISOMP4).then_some(reader)
}

fn tags(reader: &mut dyn FormatReader) -> Vec<MetadataRevision> {
    let mut metadata = reader.metadata();
    let mut tags = Vec::new();
    while let Some(older) = metadata.pop() {
        tags.push(older);
    }
    tags.extend(metadata.current().cloned());
    tags.sort_by_key(|tag| tag.info.metadata == METADATA_ID_ID3V1);
    tags
}

fn song(store: &Store) -> Option<Vec<u8>> {
    let mut reader = open(store)?;
    let media = reader.media_info();
    let length = media.time_base.zip(media.duration).and_then(|(base, duration)| base.calc_duration(duration)).map_or(0., |time| time.as_secs_f64());
    let tags = tags(&mut *reader);
    let [mut title, mut artist, mut other] = [""; 3];
    for tag in tags.iter().flat_map(|tags| &tags.media.tags) {
        let found = match tag.raw.key.to_ascii_uppercase().as_str() {
            "TIT2" | "TT2" | "\u{a9}NAM" | "TITLE" => &mut title,
            "TPE1" | "TP1" | "\u{a9}ART" | "ARTIST" => &mut artist,
            "AART" | "\u{a9}WRT" => &mut other,
            _ => continue,
        };
        if found.is_empty() {
            *found = match &tag.raw.value {
                RawValue::String(text) => text,
                RawValue::StringList(list) => list.first().map_or("", String::as_str),
                _ => "",
            };
        }
    }
    let mut out = vec![1];
    out.extend_from_slice(&if length <= MAX_SECONDS { length } else { 0. }.to_be_bytes());
    for text in [title, if artist.is_empty() { other } else { artist }] {
        put(&mut out, text[..text.floor_char_boundary(MAX_TEXT)].as_bytes());
    }
    Some(out)
}

fn cover(store: &Store) -> Option<Vec<u8>> {
    let tags = tags(&mut *open(store)?);
    let picture = tags.iter().flat_map(|tags| &tags.media.visuals).find(|picture| !picture.data.is_empty())?;
    let mut out = vec![1];
    put(&mut out, &picture.data);
    Some(out)
}
