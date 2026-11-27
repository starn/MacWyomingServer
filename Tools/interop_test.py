#!/usr/bin/env python3
"""Test d'interopérabilité avec la bibliothèque Python officielle « wyoming ».

Reproduit les appels de l'intégration Home Assistant (homeassistant/components/wyoming):
  - data.py   : Describe -> Info.from_event, détection des services installés
  - stt.py    : Transcribe(language) + AudioStart + AudioChunk... + AudioStop -> Transcript
  - tts.py    : Synthesize(text, voice) -> AudioStart/AudioChunk.../AudioStop -> WAV

Usage :
  pip install wyoming
  python3 Tools/interop_test.py 127.0.0.1 10300     # app macOS ou wyoming-dev-server
  python3 Tools/interop_test.py 127.0.0.1 10300 --wav reponse.wav --stt-wav phrase.wav

Avec --stt-wav, le fichier (WAV PCM 16 bits) est envoyé comme le ferait Home Assistant.
"""

import argparse
import asyncio
import io
import socket
import sys
import time
import wave

from wyoming.asr import Transcribe, Transcript
from wyoming.audio import AudioChunk, AudioChunkConverter, AudioStart, AudioStop
from wyoming.client import AsyncTcpClient
from wyoming.error import Error
from wyoming.info import Describe, Info
from wyoming.tts import Synthesize, SynthesizeVoice


async def describe(host, port) -> Info:
    async with AsyncTcpClient(host, port) as client:
        await client.write_event(Describe().event())
        while True:
            event = await asyncio.wait_for(client.read_event(), 10)
            assert event is not None, "connexion fermée avant info"
            if Info.is_type(event.type):
                return Info.from_event(event)


async def transcribe(host, port, language, pcm: bytes, rate=16000, width=2, channels=1, chunk=2048) -> str:
    async with AsyncTcpClient(host, port) as client:
        await client.write_event(Transcribe(language=language).event())
        await client.write_event(AudioStart(rate=rate, width=width, channels=channels).event())
        for i in range(0, len(pcm), chunk):
            await client.write_event(
                AudioChunk(rate=rate, width=width, channels=channels, audio=pcm[i : i + chunk]).event()
            )
        await client.write_event(AudioStop().event())
        while True:
            event = await asyncio.wait_for(client.read_event(), 60)
            assert event is not None, "connexion fermée avant transcript"
            if Error.is_type(event.type):
                raise RuntimeError(f"erreur STT : {Error.from_event(event)}")
            if Transcript.is_type(event.type):
                return Transcript.from_event(event).text


async def synthesize(host, port, text, voice_name=None) -> bytes:
    """Même logique que WyomingTtsProvider.async_get_tts_audio : construit un WAV."""
    async with AsyncTcpClient(host, port) as client:
        voice = SynthesizeVoice(name=voice_name) if voice_name else None
        await client.write_event(Synthesize(text=text, voice=voice).event())
        with io.BytesIO() as wav_io:
            wav_writer = None
            while True:
                event = await asyncio.wait_for(client.read_event(), 60)
                assert event is not None, "connexion fermée pendant la synthèse"
                if Error.is_type(event.type):
                    raise RuntimeError(f"erreur TTS : {Error.from_event(event)}")
                if AudioStop.is_type(event.type):
                    break
                if AudioChunk.is_type(event.type):
                    chunk = AudioChunk.from_event(event)
                    if wav_writer is None:
                        wav_writer = wave.open(wav_io, "wb")
                        wav_writer.setframerate(chunk.rate)
                        wav_writer.setsampwidth(chunk.width)
                        wav_writer.setnchannels(chunk.channels)
                    wav_writer.writeframes(chunk.audio)
            assert wav_writer is not None, "aucun audio reçu"
            wav_writer.close()
            return wav_io.getvalue()


def raw_fragmented_describe(host, port):
    """Envoie un describe octet par octet sur une socket brute et lit la réponse."""
    payload = b'{"type": "describe"}\n'
    with socket.create_connection((host, port), timeout=10) as s:
        for b in payload:
            s.sendall(bytes([b]))
            time.sleep(0.002)
        data = b""
        while b"\n" not in data:
            data += s.recv(65536)
        header = data.split(b"\n", 1)[0]
        assert b'"type":"info"' in header.replace(b" ", b""), header


def raw_invalid_length(host, port):
    with socket.create_connection((host, port), timeout=10) as s:
        s.sendall(b'{"type":"audio-chunk","payload_length":-1}\n')
        data = b""
        while True:
            chunk = s.recv(65536)
            if not chunk:
                break
            data += chunk
        assert b'"type":"error"' in data.replace(b" ", b""), data


def read_wav_pcm(path):
    with wave.open(path, "rb") as w:
        assert w.getsampwidth() == 2, "WAV 16 bits attendu"
        pcm = w.readframes(w.getnframes())
        conv = AudioChunkConverter(rate=16000, width=2, channels=1)
        chunk = AudioChunk(rate=w.getframerate(), width=2, channels=w.getnchannels(), audio=pcm)
        return conv.convert(chunk).audio


async def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("host")
    ap.add_argument("port", type=int)
    ap.add_argument("--wav", help="enregistre la réponse TTS dans ce fichier")
    ap.add_argument("--stt-wav", help="fichier WAV à transcrire (sinon silence)")
    ap.add_argument("--text", default="Il est dix heures et la lumière du salon est allumée.")
    args = ap.parse_args()
    h, p = args.host, args.port

    info = await describe(h, p)
    asr = [a for a in info.asr if a.installed]
    tts = [t for t in info.tts if t.installed]
    print(f"✔ info : asr={[a.name for a in info.asr]} tts={[t.name for t in info.tts]}")
    assert info.asr and info.tts, "les deux services doivent être déclarés"
    languages = sorted({lang for m in info.asr[0].models for lang in m.languages})
    voices = [v.name for v in info.tts[0].voices if v.installed]
    print(f"  langues STT={languages} voix={voices[:3]}{'…' if len(voices) > 3 else ''}")
    print(f"  STT installé={bool(asr)} TTS installé={bool(tts)}")
    assert info.satellite is None

    raw_fragmented_describe(h, p)
    print("✔ describe fragmenté octet par octet")
    raw_invalid_length(h, p)
    print("✔ longueur invalide → error + fermeture")

    if asr:
        pcm = read_wav_pcm(args.stt_wav) if args.stt_wav else bytes(16000 * 2)
        text = await transcribe(h, p, languages[0].split("-")[0], pcm)
        print(f"✔ STT : {text!r}")

    wav = await synthesize(h, p, args.text, voices[0] if voices else None)
    with wave.open(io.BytesIO(wav)) as w:
        print(f"✔ TTS : {w.getnframes() / w.getframerate():.2f} s, {w.getframerate()} Hz, "
              f"{w.getsampwidth() * 8} bits, {w.getnchannels()} canal(aux)")
    if args.wav:
        with open(args.wav, "wb") as f:
            f.write(wav)
        print(f"  écrit dans {args.wav}")

    # Requêtes simultanées : 3 TTS + 3 describe en parallèle.
    results = await asyncio.gather(
        *[synthesize(h, p, f"test {i}") for i in range(3)], *[describe(h, p) for _ in range(3)]
    )
    assert all(results)
    print("✔ 6 requêtes simultanées")
    print("OK")


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except Exception as exc:  # noqa: BLE001
        print(f"ÉCHEC : {exc}", file=sys.stderr)
        sys.exit(1)
