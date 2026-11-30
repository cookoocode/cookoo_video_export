#!/usr/bin/env python3
"""Check the legacy mux waveform and video timing on macOS or an iOS simulator."""
import argparse
from array import array
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SWIFT = ROOT / "darwin/cookoo_video_export/Sources/cookoo_video_export"


def run(*args):
    subprocess.run(args, check=True)


def waveform(path):
    samples = array("h")
    samples.frombytes(subprocess.check_output([
        "ffmpeg", "-v", "error", "-i", str(path), "-map", "0:a:0",
        "-ac", "1", "-ar", "8000", "-f", "s16le", "-",
    ]))
    return samples


def measure(reference, exported, start):
    first = start * 8000
    window = reference[first:first + 3200:4]

    def score(shift):
        sample = exported[first + shift:first + shift + 3200:4]
        return sum(a * b for a, b in zip(window, sample)) / (
            sum(value * value for value in sample) ** 0.5
        )

    # Correlate the same waveform window across offsets, at 1 ms intervals.
    return max(range(-800, 801, 8), key=score) / 8


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--simulator", help="Booted arm64 iOS simulator UUID")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as temporary:
        work = Path(temporary)
        cli = work / "main.swift"
        production = (SWIFT / "AudioMux.swift").read_text()
        source, shim, body = production.partition("/// Encode mixed PCM")
        assert shim and source.startswith("import AVFoundation")
        # The native implementation needs AVFoundation but no Flutter runtime.
        cli.write_text("import AVFoundation\n" + shim + body + """
struct CompositeFailure: Error {
  let message: String
  init(_ message: String) { self.message = message }
}
let args = CommandLine.arguments
_ = try AudioMuxJob().run([
  "videoPath": args[1], "audioPath": args[2], "path": args[3], "loop": false
])
""")
        binary = work / "mux"
        compile_args = ["xcrun", "swiftc"]
        launcher = []
        if args.simulator:
            sdk = subprocess.check_output(
                ["xcrun", "--sdk", "iphonesimulator", "--show-sdk-path"], text=True
            ).strip()
            compile_args = [
                "xcrun", "--sdk", "iphonesimulator", "swiftc", "-sdk", sdk,
                "-target", "arm64-apple-ios15.0-simulator",
            ]
            launcher = ["xcrun", "simctl", "spawn", args.simulator]
        run(*compile_args, str(cli), str(SWIFT / "DarwinAacEditList.swift"), "-o", str(binary))
        video, source_audio, output = [str(work / name) for name in
                                      ("video.mp4", "audio.wav", "output.mp4")]
        run("ffmpeg", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30",
            "-t", "5", "-c:v", "libx264", video)
        run("ffmpeg", "-v", "error", "-f", "lavfi", "-i", "anoisesrc=r=48000:d=5:seed=37",
            "-c:a", "pcm_s16le", source_audio)
        run(*launcher, str(binary), video, source_audio, output)
        reference, exported = waveform(source_audio), waveform(output)
        lags = [measure(reference, exported, start) for start in (1, 4)]
        print(f"Legacy AudioMux waveform offsets at 1 and 4 seconds: {lags} ms")
        assert all(abs(lag) <= 1 for lag in lags), lags
        assert abs(len(reference) - len(exported)) <= 8, "Audible duration changed"
        frames = subprocess.check_output([
            "ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
            "stream=nb_frames", "-of", "csv=p=0", output,
        ], text=True)
        assert int(frames) == 150, frames


if __name__ == "__main__":
    main()
