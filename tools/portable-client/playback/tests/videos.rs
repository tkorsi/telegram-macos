use client_playback::inspect;
use image::{RgbaImage, imageops::{rotate90, rotate180, rotate270}};

const TONE: &[u8] = include_bytes!("media/tone.mp4");
const BLOCK: usize = 256 << 10;

type Clip = (f64, [u32; 2], bool, bool);

fn ask(question: u8, limit: [u32; 2], data: &[u8]) -> Option<Vec<u8>> {
    let mut asked = vec![0];
    loop {
        let mut request = [&[question][..], limit.map(u32::to_be_bytes).as_flattened(), &(data.len() as u64).to_be_bytes(), &(asked.len() as u32).to_be_bytes()].concat();
        for &offset in &asked {
            let part = &data[offset..data.len().min(offset + BLOCK)];
            request.extend([&(offset as u64).to_be_bytes()[..], &(part.len() as u32).to_be_bytes(), part].concat());
        }
        let reply = inspect(&request)?;
        if reply[0] == 1 {
            return Some(reply[1..].to_vec());
        }
        asked.push(u64::from_be_bytes(reply[1..].try_into().unwrap()) as usize);
    }
}

fn word(bytes: &[u8], at: usize) -> u32 {
    u32::from_be_bytes(bytes[at..at + 4].try_into().unwrap())
}

fn video(data: &[u8]) -> Option<Clip> {
    let reply = ask(3, [1; 2], data)?;
    assert_eq!(reply.len(), 18);
    Some((f64::from_be_bytes(reply[..8].try_into().unwrap()), [word(&reply, 8), word(&reply, 12)], reply[16] == 1, reply[17] == 1))
}

fn frame(limit: [u32; 2], data: &[u8]) -> Option<RgbaImage> {
    let reply = ask(4, limit, data)?;
    assert_eq!(word(&reply, 8) as usize, reply.len() - 12);
    RgbaImage::from_raw(word(&reply, 0), word(&reply, 4), reply[12..].to_vec())
}

fn upload(data: &[u8]) -> Option<(Clip, (u32, u32))> {
    let clip = video(data);
    let frame = frame([320; 2], data).map(|frame| frame.dimensions());
    assert_eq!(clip.is_some(), frame.is_some());
    clip.zip(frame)
}

fn at(bytes: &[u8], name: &[u8]) -> usize {
    bytes.windows(name.len()).position(|part| part == name).unwrap()
}

#[test]
fn prepares_an_mp4_without_claiming_tail_metadata_can_stream() {
    assert_eq!(upload(TONE), Some(((4., [320, 180], true, false), (320, 180))));
    assert!([0, 5].iter().all(|&question| ask(question, [320; 2], TONE).is_none()));
}

#[test]
fn checks_track_transforms_edits_and_sample_bounds() {
    let mut rotated = TONE.to_vec();
    let start = at(TONE, b"tkhd") + 44;
    let rotation = [0i32, 65536, 0, -65536, 0].map(i32::to_be_bytes).concat();
    rotated[start..start + rotation.len()].copy_from_slice(&rotation);
    assert_eq!(upload(&rotated), Some(((4., [180, 320], true, false), (180, 320))));
    for (name, offset, value) in [
        (b"tkhd", 44, 1),
        (b"elst", 16, 90000),
        (b"stco", 12, 8),
        (b"stco", 12, u32::MAX),
        (b"ftyp", 4, 0),
        (b"avcC", 4, 0),
        (b"mdhd", 16, 90000),
        (b"stco", 484, at(TONE, b"moov") as u32),
    ] {
        let mut invalid = TONE.to_vec();
        let pos = at(TONE, name) + offset;
        invalid[pos..pos + 4].copy_from_slice(&value.to_be_bytes());
        assert!(upload(&invalid).is_none(), "{name:?}");
    }
    assert!(upload(&TONE[..TONE.len() - 1]).is_none());
    assert!(upload(include_bytes!("media/tone.mp3")).is_none());
}

#[test]
fn refuses_a_second_video() {
    let [moov, first, tags] = [b"moov", b"trak", b"udta"].map(|name| at(TONE, name) - 4);
    let sound = TONE.windows(4).rposition(|name| name == b"trak").unwrap() - 4;
    let with = |tracks: &[&[u8]]| {
        let metadata = [&TONE[moov + 4..first], &tracks.concat(), &TONE[tags..]].concat();
        [&TONE[..moov], &(metadata.len() as u32 + 4).to_be_bytes(), &metadata].concat()
    };
    let video = &TONE[first..sound];
    let mut other = video.to_vec();
    let id = at(video, b"tkhd") + 16;
    other[id..id + 4].copy_from_slice(&7u32.to_be_bytes());
    assert_eq!(upload(&with(&[video, &TONE[sound..tags]])), upload(TONE));
    assert_eq!(upload(&with(&[&other])), Some(((4., [320, 180], false, false), (320, 180))));
    assert!(upload(&with(&[video, &other])).is_none());
}

#[test]
fn fast_start_requires_the_complete_metadata_before_the_samples() {
    let begin = at(TONE, b"mdat") - 4;
    let end = at(TONE, b"moov") - 4;
    let mut metadata = TONE[end..].to_vec();
    let adjustment = metadata.len() as u32;
    for i in 0..metadata.len() - 4 {
        if &metadata[i..i + 4] == b"stco" {
            let read = |bytes: &[u8]| u32::from_be_bytes(bytes[..4].try_into().unwrap());
            let count = read(&metadata[i + 8..]) as usize;
            for entry in metadata[i + 12..].chunks_exact_mut(4).take(count) {
                entry.copy_from_slice(&(read(entry) + adjustment).to_be_bytes());
            }
        }
    }
    let data = [&TONE[..begin], &metadata, &TONE[begin..end]].concat();
    assert!(video(&data).unwrap().3);
    assert!(upload(&data[..data.len() - 1]).is_none());
}

#[test]
fn tolerates_one_millisecond_of_aac_edit_rounding_but_not_trimming() {
    let audio = TONE.windows(4).rposition(|name| name == b"elst").unwrap() + 12;
    for (timescale, delta, accepted) in [(1000i32, -1, true), (1000, 1, true), (100, 1, false), (1000, 2, false), (44100, 4410, false)] {
        let mut data = TONE.to_vec();
        let movie = at(TONE, b"mvhd") + 16;
        data[movie..movie + 4].copy_from_slice(&timescale.to_be_bytes());
        for (name, offset) in [(b"mvhd", 20), (b"tkhd", 24), (b"elst", 12)] {
            for (i, _) in TONE.windows(4).enumerate().filter(|(_, bytes)| bytes == name) {
                let pos = i + offset;
                let duration = 4 * timescale - if pos == audio { delta } else { 0 };
                data[pos..pos + 4].copy_from_slice(&duration.to_be_bytes());
            }
        }
        assert_eq!(upload(&data).map(|clip| clip.0.0), accepted.then_some(4.), "scale {timescale}, difference {delta}");
    }
}

#[test]
fn the_first_frame_fits_into_its_limits() {
    let whole = frame([2048; 2], TONE).unwrap();
    assert_eq!(whole.dimensions(), (320, 180));
    let start = at(TONE, b"tkhd") + 44;
    let turned = [[0i32, 1, 0, -1, 0], [-1, 0, 0, 0, -1], [0, -1, 0, 1, 0]].map(|matrix| {
        let mut data = TONE.to_vec();
        data[start..start + 20].copy_from_slice(&matrix.map(|value| (value * 65536).to_be_bytes()).concat());
        data
    });
    for (data, expected) in turned.iter().zip([rotate90(&whole), rotate180(&whole), rotate270(&whole)]) {
        assert!(frame([2048; 2], data).unwrap() == expected, "{:?}", expected.dimensions());
    }
    for (data, limit, size) in [(TONE, [100, 2048], (100, 56)), (TONE, [2048, 90], (160, 90)), (TONE, [1, 1], (1, 1)), (&turned[0], [2048, 160], (90, 160)), (&turned[2], [45, 320], (45, 80))] {
        assert_eq!(frame(limit, data).unwrap().dimensions(), size, "{limit:?}");
    }
    for limit in [[0, 320], [320, 0], [2049, 320], [320, 2049]] {
        assert!(frame(limit, TONE).is_none(), "{limit:?}");
    }
}

#[test]
fn a_video_without_sound_or_with_a_damaged_frame_keeps_its_facts() {
    let sound = TONE.windows(4).rposition(|name| name == b"trak").unwrap();
    let mut silent = TONE.to_vec();
    silent[sound..sound + 4].copy_from_slice(b"free");
    assert_eq!(upload(&silent), Some(((4., [320, 180], false, false), (320, 180))));
    let mut damaged = TONE.to_vec();
    let first = at(TONE, b"mdat") + 4;
    damaged[first..first + 4000].fill(0xff);
    assert_eq!(video(&damaged), video(TONE));
    assert!(frame([320; 2], &damaged).is_none());
}
