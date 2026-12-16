import asyncio
import json
import os
import re
import numpy as np
import httpx
from fastapi import FastAPI, WebSocket, WebSocketDisconnect
from faster_whisper import WhisperModel
from kokoro_onnx import Kokoro
import torch

app = FastAPI()

OLLAMA_URL = os.getenv("OLLAMA_URL", "http://127.0.0.1:11434")
WHISPER_MODEL_SIZE = os.getenv("WHISPER_MODEL", "base.en")
KOKORO_MODEL_PATH = os.getenv("KOKORO_MODEL", "kokoro-v1.0.onnx")
KOKORO_VOICES_PATH = os.getenv("KOKORO_VOICES", "voices-v1.0.bin")

print("Loading Silero VAD...")
vad_model, _ = torch.hub.load(
    repo_or_dir="snakers4/silero-vad",
    model="silero_vad",
    force_reload=False,
    onnx=True,
)

print(f"Loading Faster-Whisper ({WHISPER_MODEL_SIZE})...")
stt_model = WhisperModel(WHISPER_MODEL_SIZE, device="cpu", compute_type="int8")

print("Loading Kokoro-82M ONNX...")
tts_model = Kokoro(KOKORO_MODEL_PATH, KOKORO_VOICES_PATH)

SAMPLE_RATE_IN = 16000
VAD_WINDOW_SAMPLES = 512  # 32 ms at 16 kHz
SILENCE_CHUNKS_TO_COMMIT = 22  # ~700 ms silence triggers turn end

MIC_PROFILES = {
    "phone": {
        "rms_threshold": 0.013,       # Discerning: rejects distant TV/room noise
        "vad_prob_threshold": 0.78,  # Strict speech confidence
        "interrupt_chunks": 8,       # ~256 ms sustained speech to trigger
        "min_speech_sec": 0.35,      # Ignore brief room clicks/thumps
    },
    "bluetooth": {
        "rms_threshold": 0.007,       # Flexible: handles lower BT SCO mic gain
        "vad_prob_threshold": 0.65,  # Tolerates BT narrowband frequency roll-off
        "interrupt_chunks": 5,       # ~160 ms to catch short words like "okay"
        "min_speech_sec": 0.22,      # Allow crisp 1-word replies
    },
}


@app.get("/health")
async def health():
    return {"status": "ok"}


@app.websocket("/ws/voice")
async def voice_ws(ws: WebSocket):
    await ws.accept()
    print("Voice client connected")

    # Session defaults (overridden by client config JSON)
    model_name = "llama3.2"
    voice_name = "af_heart"
    audio_route = "phone"
    profile = MIC_PROFILES[audio_route]
    history = []

    audio_buffer = bytearray()
    speech_buffer = bytearray()
    is_speaking = False
    silence_counter = 0
    speech_counter = 0
    generation_task: asyncio.Task | None = None

    async def send_json(payload: dict):
        try:
            await ws.send_text(json.dumps(payload))
        except Exception:
            pass

    async def cancel_generation():
        nonlocal generation_task
        if generation_task and not generation_task.done():
            generation_task.cancel()
            try:
                await generation_task
            except asyncio.CancelledError:
                pass
        generation_task = None

    async def run_turn(user_audio_bytes: bytes):
        nonlocal history
        try:
            # 1. Transcribe 16kHz mono s16le PCM -> float32
            pcm_int16 = np.frombuffer(user_audio_bytes, dtype=np.int16)
            if len(pcm_int16) < SAMPLE_RATE_IN * profile["min_speech_sec"]:
                await send_json({"type": "state", "state": "listening"})
                return

            audio_f32 = pcm_int16.astype(np.float32) / 32768.0
            segments, _ = await asyncio.to_thread(
                stt_model.transcribe,
                audio_f32,
                beam_size=1,
                vad_filter=True,
            )
            transcript = " ".join(s.text.strip() for s in segments).strip()
            if not transcript:
                await send_json({"type": "state", "state": "listening"})
                return

            print(f"[USER] {transcript}", flush=True)
            await send_json({"type": "transcript", "role": "user", "text": transcript})
            await send_json({"type": "state", "state": "thinking"})

            history.append({"role": "user", "content": transcript})
            messages = [m for m in history[-12:] if m.get("role") != "system"]

            # 2. Stream Ollama response & synthesize sentence-by-sentence
            sentence_buf = ""
            full_reply = ""
            started_speaking = False

            async with httpx.AsyncClient(timeout=60.0) as client:
                async with client.stream(
                    "POST",
                    f"{OLLAMA_URL}/api/chat",
                    json={"model": model_name, "messages": messages, "stream": True},
                ) as resp:
                    resp.raise_for_status()
                    async for line in resp.aiter_lines():
                        if not line:
                            continue
                        data = json.loads(line)
                        token = data.get("message", {}).get("content", "")
                        if token:
                            sentence_buf += token
                            full_reply += token

                            # Flush complete sentences to Kokoro TTS
                            parts = re.split(r"(?<=[.!?])\s+", sentence_buf)
                            if len(parts) > 1:
                                for sentence in parts[:-1]:
                                    clean = re.sub(r"[*#_`~]", "", sentence).strip()
                                    if clean:
                                        if not started_speaking:
                                            started_speaking = True
                                            await send_json({"type": "state", "state": "speaking"})
                                        await stream_tts(clean)
                                sentence_buf = parts[-1]

                        if data.get("done"):
                            break

            # Flush trailing fragment
            tail = re.sub(r"[*#_`~]", "", sentence_buf).strip()
            if tail:
                if not started_speaking:
                    await send_json({"type": "state", "state": "speaking"})
                await stream_tts(tail)

            if full_reply.strip():
                history.append({"role": "assistant", "content": full_reply.strip()})
                print(f"[ASSISTANT] {full_reply.strip()}", flush=True)
                await send_json({"type": "transcript", "role": "assistant", "text": full_reply.strip()})

            await send_json({"type": "state", "state": "listening"})

        except asyncio.CancelledError:
            raise
        except Exception as e:
            print(f"Turn error: {e}")
            await send_json({"type": "error", "message": str(e)})
            await send_json({"type": "state", "state": "listening"})

    async def stream_tts(text: str):
        samples, _ = await asyncio.to_thread(
            tts_model.create,
            text,
            voice=voice_name,
            speed=1.0,
            lang="en-us",
        )
        pcm16 = np.clip(samples * 32767.0, -32768, 32767).astype(np.int16).tobytes()
        # Stream 24 kHz PCM in ~100 ms chunks (4800 bytes) for low latency & fast barge-in
        chunk_bytes = 4800
        for i in range(0, len(pcm16), chunk_bytes):
            await ws.send_bytes(pcm16[i : i + chunk_bytes])
            await asyncio.sleep(0)

    try:
        await send_json({"type": "state", "state": "listening"})
        while True:
            msg = await ws.receive()
            if msg["type"] == "websocket.disconnect":
                break

            if "text" in msg and msg["text"]:
                cfg = json.loads(msg["text"])
                if cfg.get("type") == "config":
                    model_name = cfg.get("model", model_name)
                    voice_name = cfg.get("voice", voice_name)
                    if cfg.get("history"):
                        history = [m for m in cfg["history"] if m.get("role") != "system"]
                    route = cfg.get("audio_route", audio_route).lower()
                    if route in MIC_PROFILES:
                        audio_route = route
                        profile = MIC_PROFILES[audio_route]
                    print(f"Configured model={model_name}, voice={voice_name}, route={audio_route} ({profile})", flush=True)
                elif cfg.get("type") == "interrupt":
                    await cancel_generation()
                    await send_json({"type": "clear_audio"})
                    await send_json({"type": "state", "state": "listening"})

            elif "bytes" in msg and msg["bytes"]:
                audio_buffer.extend(msg["bytes"])
                bytes_per_window = VAD_WINDOW_SAMPLES * 2

                while len(audio_buffer) >= bytes_per_window:
                    frame_bytes = bytes(audio_buffer[:bytes_per_window])
                    del audio_buffer[:bytes_per_window]

                    frame_f32 = (
                        np.frombuffer(frame_bytes, dtype=np.int16).astype(np.float32)
                        / 32768.0
                    )
                    rms = float(np.sqrt(np.mean(frame_f32 * frame_f32)))
                    speech_prob = (
                        vad_model(torch.from_numpy(frame_f32), SAMPLE_RATE_IN).item()
                        if rms >= profile["rms_threshold"]
                        else 0.0
                    )

                    if speech_prob > profile["vad_prob_threshold"]:
                        speech_counter += 1
                        silence_counter = 0
                        speech_buffer.extend(frame_bytes)

                        # Barge-in: user started speaking while assistant is thinking/speaking
                        if (
                            not is_speaking
                            and speech_counter >= profile["interrupt_chunks"]
                        ):
                            is_speaking = True
                            if generation_task and not generation_task.done():
                                await cancel_generation()
                                await send_json({"type": "clear_audio"})
                            await send_json({"type": "state", "state": "user_speaking"})
                    else:
                        if is_speaking:
                            silence_counter += 1
                            speech_buffer.extend(frame_bytes)
                            if silence_counter >= SILENCE_CHUNKS_TO_COMMIT:
                                utterance = bytes(speech_buffer)
                                speech_buffer.clear()
                                is_speaking = False
                                silence_counter = 0
                                speech_counter = 0
                                await cancel_generation()
                                generation_task = asyncio.create_task(
                                    run_turn(utterance)
                                )
                        else:
                            speech_counter = 0
                            # Keep ~200 ms rolling pre-roll buffer
                            speech_buffer.extend(frame_bytes)
                            max_preroll = SAMPLE_RATE_IN * 2 // 5
                            if len(speech_buffer) > max_preroll:
                                del speech_buffer[:-max_preroll]

    except WebSocketDisconnect:
        print("Voice client disconnected")
    finally:
        await cancel_generation()
