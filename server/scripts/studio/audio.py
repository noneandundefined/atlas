"""Procedural score and optional offline Russian speech on the same integer clock."""
from functools import lru_cache
import io
import json
from pathlib import Path
import shutil
import subprocess
import sys
import wave

import numpy as np
from PIL import ImageDraw, ImageFont

RATE = 48000
OWNER_RATE = 16000
OWNER_MAX_BYTES = 30 * OWNER_RATE * 2
SPF = RATE // 30
FF = ["ffmpeg", "-nostdin", "-hide_banner"]
PIPER_LIB = Path("/usr/lib/atlas/tts")
PIPER_MODEL = Path("/usr/share/atlas/tts/ru_RU-dmitri-medium.onnx")
VOICE = {
    "coins": ("Что выберешь?", "Рубль удваивается на каждом шаге.", "Сравни с миллионом."),
    "scales": ("Что перевесит?", "У каждой сделки свой вес.", "Сравни суммы на чашах."),
    "hands": ("Сколько останется?", "За каждую потерю приходится платить.", "Посчитай остаток."),
    "rewind": ("Откуда итог?", "Вернёмся к последней операции.", "Вот как менялся итог."),
    "audit": ("Где подмена?", "Сверим строки с оригиналом.", "Вот результат сверки."),
    "receipt": ("Видишь повтор?", "Смотри на номера платежей.", "Один номер дважды."),
    "chart": ("Куда дальше?", "Сначала реши сам.", "Открываем график."),
    "towers": ("Что выше?", "Сравниваем в одном масштабе.", "Теперь видно разницу."),
    "pipe": ("Куда уходят деньги?", "Поток разделился.", "Проверь обе части."),
}


def pronounce(line):
    return line.replace("Atlas", "Атлас").replace("BTC", "биткоин").replace("₽", " рублей").replace("−", "минус ")


def speech(line):
    raw = subprocess.check_output(["espeak-ng", "--stdout", "-v", "ru", "-s", "155", "--", pronounce(line)],
                                  stderr=subprocess.DEVNULL, timeout=8)
    with wave.open(io.BytesIO(raw)) as stream:
        samples = np.frombuffer(stream.readframes(RATE * 10), dtype="<i2").astype(float) / 32768
        return np.interp(np.arange(0, len(samples), stream.getframerate() / RATE),
                         np.arange(len(samples)), samples)


def stamp(sample):
    ms = sample * 1000 // RATE
    return f"00:00:{ms // 1000:02}.{ms % 1000:03}"


@lru_cache(maxsize=1)
def piper_voice():
    if not PIPER_LIB.is_dir() or not PIPER_MODEL.is_file():
        return None

    # Only the read-only image can supply Python modules or a model. Never
    # pass a model name to a downloader and never search the artifact folder.
    sys.path.insert(0, str(PIPER_LIB))
    import onnxruntime as runtime
    runtime.disable_telemetry_events()
    runtime.set_seed(3741)
    from piper_tts import PiperConfig, PiperVoice

    options = runtime.SessionOptions()
    options.intra_op_num_threads = 2
    options.inter_op_num_threads = 1
    options.log_severity_level = 3
    config = json.loads(PIPER_MODEL.with_suffix(".onnx.json").read_text(encoding="utf-8"))
    session = runtime.InferenceSession(str(PIPER_MODEL), options, providers=["CPUExecutionProvider"])
    return PiperVoice(session=session, config=PiperConfig.from_dict(config))


def russian_line(line, speed):
    voice = piper_voice()
    if voice is not None:
        from piper_tts import SynthesisConfig

        # Preserve the model's natural prosody and use time stretching only
        # for the remaining small difference from the scene duration.
        config = SynthesisConfig(length_scale=max(.80, .96 * 155 / speed), sentence_silence=.12)
        raw = io.BytesIO()
        with wave.open(raw, "wb") as stream:
            voice.synthesize_wav(line, stream, config)
        return decode_voice(raw.getvalue())

    if not shutil.which("espeak-ng"):
        raise ValueError("voice_missing")
    # Keep owner text out of process arguments. No SSML or phoneme input.
    raw = subprocess.check_output(
        ["espeak-ng", "--stdout", "--stdin", "-b", "1", "-v", "ru", "-z",
         "-a", "92", "-p", "46", "-s", str(speed)],
        input=line.encode("utf-8"), stderr=subprocess.DEVNULL, timeout=8)
    return decode_voice(raw)


def decode_voice(raw):
    if not raw:
        raise ValueError("speech_empty")
    with wave.open(io.BytesIO(raw)) as stream:
        rate = stream.getframerate()
        if stream.getnchannels() != 1 or stream.getsampwidth() != 2 or not rate:
            raise ValueError("speech_format")
        # eSpeak's stdout WAV header does not know the final sample count.
        data = stream.readframes(31 * rate)
    if len(data) > 30 * rate * 2:
        raise ValueError("speech_too_long")
    if not data:
        raise ValueError("speech_empty")
    return data, rate


def narration(line, samples):
    # Leave space for the scene transition and the final soundtrack fade.
    seconds = (samples - 3*SPF) / RATE
    if seconds <= 0:
        raise ValueError("speech_too_long")
    data, rate = russian_line(line, 155)
    ratio = len(data) / (2 * rate * seconds)
    if ratio > 1.10:
        data, rate = russian_line(line, min(220, round(155 * ratio)))
        ratio = len(data) / (2 * rate * seconds)

    # Reserve silence for the overlap window of atempo so the last consonant
    # survives flushing. Filter at the voice's native rate before resampling.
    filters = ["highpass=f=80", "equalizer=f=3500:t=q:w=1:g=-2", "lowpass=f=9000"]
    if ratio > 1:
        filters.extend(["apad=pad_dur=0.07", f"atempo={min(1.25, ratio * 1.012):.6f}"])
    filters.append(f"aresample={RATE}:filter_size=48")
    raw = subprocess.check_output(
        [*FF, "-v", "error", "-f", "s16le", "-ar", str(rate), "-ac", "1", "-i", "pipe:0",
         "-af", ",".join(filters), "-f", "f32le", "pipe:1"],
        input=data, stderr=subprocess.DEVNULL, timeout=8)
    voice = np.frombuffer(raw, dtype="<f4")
    active = np.flatnonzero(np.abs(voice) > 1 / 32768)
    if not len(active):
        raise ValueError("speech_empty")
    voice = voice[:active[-1]+1]
    if len(voice) > samples - 2*SPF:
        raise ValueError("speech_too_long")
    rms = np.sqrt(np.mean(voice**2))
    return voice * min(.14 / rms, .95 / np.abs(voice).max())


def scene_voices(plan):
    scenes = plan["facts"]["scenes"]
    marks = [*plan["hits"], plan["frames"]]
    if (not 2 <= len(scenes) <= 6 or len(marks) != len(scenes)+1 or marks[0] != 0
            or any(type(mark) is not int for mark in marks) or not 240 <= marks[-1] <= 900
            or any(a >= b for a, b in zip(marks, marks[1:]))):
        raise ValueError("speech_timing")
    cues = []
    for scene, first, last in zip(scenes, marks, marks[1:]):
        line = scene.get("line")
        if (not isinstance(line, str) or not line.strip() or len(line) > 78 or not line.isprintable()
                or "-->" in line or "[[" in line):
            raise ValueError("speech_line")
        audio = narration(line, (last-first)*SPF)
        start = first * SPF
        cues.append((start, start + len(audio), line, audio))
    return cues


def template_voices(plan):
    prompts = VOICE[plan["mechanic"]]
    frames = plan["frames"]
    marks = [3, frames // 3, max(plan["reveal"], frames * 2 // 3), frames]
    cues = []
    for i, line in enumerate(prompts):
        if plan["mechanic"] == "coins" and i == 2 and plan["facts"]["target_minor"] != 100000000:
            line = "Сравни две суммы."
        if plan["topic"] == "savings" and i == 1:
            line = "Сравни экономию и расходы."
        start = marks[i] * SPF
        audio = speech(line)
        if start + len(audio) + 2 * SPF > marks[i+1] * SPF:
            line = ("Смотри.", "Проверим.", "Итог.")[i]
            audio = speech(line)
        if start + len(audio) > marks[i+1] * SPF:
            raise ValueError("speech_too_long")
        cues.append((start, start + len(audio), line, audio))
    return cues


def voices(plan, directory):
    if plan["mechanic"] != "explainer" and not shutil.which("espeak-ng"):
        raise ValueError("voice_missing")
    cues = scene_voices(plan) if plan["mechanic"] == "explainer" else template_voices(plan)
    for ext in ("vtt", "srt"):
        text = "WEBVTT\n\n" if ext == "vtt" else ""
        for i, (start, end, line, _) in enumerate(cues, 1):
            interval = stamp(start) + " --> " + stamp(end)
            if ext == "srt":
                interval = interval.replace(".", ",")
            text += f"{i}\n{interval}\n{line}\n\n"
        (directory / f"speech.{ext}").write_text(text, encoding="utf-8")
    (directory / "speech.txt").write_text("\n".join(row[2] for row in cues), encoding="utf-8")
    return cues


def subtitle(frame, canvas, cues):
    for start, end, line, _ in cues:
        if start <= frame * SPF < end:
            draw = ImageDraw.Draw(canvas)
            size = canvas.width // 24
            while size > canvas.width // 36:
                font = ImageFont.truetype("DejaVuSans-Bold.ttf", size)
                if draw.textlength(line, font) < canvas.width * .87:
                    break
                size -= 1
            if draw.textlength(line, font) > canvas.width * .88:
                raise ValueError("caption_bounds")
            x, y = canvas.width // 2, canvas.height * 86 // 100
            box = draw.textbbox((x, y), line, anchor="mm", font=font)
            pad = size // 2
            draw.rounded_rectangle((box[0]-pad, box[1]-pad, box[2]+pad, box[3]+pad), pad, "#081525")
            draw.text((x, y), line, font=font, anchor="mm", fill="#ffffff")


def measure(path):
    result = subprocess.run([*FF, "-i", str(path), "-vn", "-af",
                             "loudnorm=I=-16:TP=-1.5:LRA=9:print_format=json", "-f", "null", "-"],
                            check=True, capture_output=True, timeout=60, text=True)
    stats, _ = json.JSONDecoder().raw_decode(result.stderr[result.stderr.rindex("{"):])
    return float(stats["input_i"]), float(stats["input_tp"])


def validate_pcm(pcm):
    if type(pcm) is not bytes or not 0 < len(pcm) <= OWNER_MAX_BYTES or len(pcm) % 2:
        raise ValueError("owner_pcm_format")


def owner_bed(pcm, samples):
    """Dry mono s16le. Pad with silence instead of repeating private audio."""
    validate_pcm(pcm)
    source = np.frombuffer(pcm, dtype="<i2").astype(float) / 32768
    size = min(samples, len(source)*RATE//OWNER_RATE)
    wave_data = np.interp(np.arange(size)*OWNER_RATE/RATE, np.arange(len(source)), source)
    wave_data -= wave_data.mean()
    rms = np.sqrt(np.mean(wave_data**2))
    if rms < 1 / 32768:
        raise ValueError("owner_pcm_silent")
    wave_data *= min(.055/rms, .22/np.abs(wave_data).max())
    fade = min(RATE//20, size//2)
    ramp = .5-.5*np.cos(np.linspace(0, np.pi, fade))
    wave_data[:fade] *= ramp
    wave_data[-fade:] *= ramp[::-1]
    return np.pad(wave_data, (0, samples-size))


def procedural_bed(track, samples):
    output = np.zeros(samples)
    base = [146.83, 110., 130.81][track]
    pulse = [24000, 20000, 30000][track]
    for beat, start in enumerate(range(0, samples, pulse)):
        t = np.arange(min(pulse, samples - start)) / RATE
        root = base * 2 ** ([0, 7, 10, 5, 0, 12, 3, 7][(beat + 2*track) % 8] / 12)
        phase = 2*np.pi*root*t
        motif = np.sin(phase) + .28*np.sin(phase*2.002) + .16*np.sin(phase*3)
        output[start:start+len(t)] += .12*motif*np.exp(-t*6)*np.minimum(1, t*90)*np.minimum(1, (len(t)/RATE-t)*45)
    return output


def score(plan, mode, track, directory, cues, frames, owner_pcm=None):
    if owner_pcm is not None and (mode != "music" or cues):
        raise ValueError("owner_pcm_mode")
    if mode == "silent":
        return None
    samples = frames * SPF
    output = procedural_bed(track, samples) if owner_pcm is None else owner_bed(owner_pcm, samples)
    narrated = plan["mechanic"] == "explainer" and mode == "speech"
    if narrated:
        output *= .32
    accents = [hit * SPF for hit in plan["hits"] if hit < frames]
    if plan["mechanic"] == "coins" and len(accents) > 1:
        lo, hi = accents[-2], accents[-1]
        output[lo:hi] *= np.clip(1 - np.arange(hi-lo)/9000, 0, 1)
    for i, start in enumerate(accents):
        t = np.arange(min(RATE, samples-start)) / RATE
        metal = plan["mechanic"] in ("coins", "scales")
        freq = (620 + 26*i) if metal else (230 + 20*(i % 4))
        pitch = 2*np.pi*freq*t
        sound = (.16*np.sin(pitch) + .09*np.sin(2.42*pitch))*np.exp(-t*(10 if metal else 32))
        sound += .2*np.cos(2*np.pi*92*t)*np.exp(-t*38)
        output[start:start+len(t)] += sound * (.18 if narrated else 1)
    for start, end, _, audio in cues:
        if end > samples:
            raise ValueError("cue_bounds")
        if narrated:
            output[start:end] += audio
        else:
            output[start:end] = output[start:end]*.25 + .64*audio
    # Soft-limit transients before measuring gain so the musical bed stays audible.
    output = np.tanh(output * (2 if narrated else 8)) * .75
    output[-2400:] *= np.linspace(1, 0, 2400)
    path = directory / "music.wav"
    with wave.open(str(path), "wb") as stream:
        stream.setparams((1, 2, RATE, 0, "NONE", "NONE"))
        stream.writeframes((np.clip(output, -.99, .99)*32767).astype("<i2").tobytes())
    integrated, peak = measure(path)
    return path, min(-16 - integrated, -2 - peak), accents
