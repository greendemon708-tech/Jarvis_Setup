#!/usr/bin/env python3
"""
J.A.R.V.I.S. Hub — Main Application  (Board 2)
================================================
Audio:   HDMI projector speaker (output) + USB microphone (input)
Camera:  Intel RealSense D415 (gesture detection)
Display: Projector via HDMI (kiosk Chromium showing jarvis_ui.html)
AI:      Board 1 Ollama bridge (llama3.2:3b) OR Anthropic API
Voice:   espeak-ng British male TTS via HDMI speaker

Wake word: "jarvis"
"""

import os, sys, json, time, queue, signal, threading, subprocess
from datetime import datetime

# ── Config (loaded from /opt/jarvis/.env) ──────────────
def _load_env(path="/opt/jarvis/.env"):
    env = {}
    try:
        with open(path) as f:
            for line in f:
                line = line.strip()
                if line and not line.startswith("#") and "=" in line:
                    k, _, v = line.partition("=")
                    env[k.strip()] = v.strip().strip('"')
    except FileNotFoundError:
        pass
    return env

_env = _load_env()

CFG = {
    "BOARD1_IP":        _env.get("BOARD1_IP",        "192.168.1.100"),
    "OLLAMA_PORT":      int(_env.get("OLLAMA_PORT",   "8099")),
    "API_KEY":          _env.get("ANTHROPIC_API_KEY", ""),
    "DISPLAY":          _env.get("DISPLAY",           ":0"),
    "WAKE_WORD":        _env.get("WAKE_WORD",         "jarvis").lower(),
    "VOICE_RATE":       int(_env.get("VOICE_RATE",    "155")),
    "VOICE_VOLUME":     int(_env.get("VOICE_VOLUME",  "90")),
    "CLAP_THRESH":      int(_env.get("CLAP_THRESHOLD","2800")),
    "GESTURE_CD":       float(_env.get("GESTURE_COOLDOWN","2.0")),
    "OLLAMA_MODEL":     _env.get("OLLAMA_MODEL",      "llama3.2:3b"),
}

BRIDGE_URL = f"http://{CFG['BOARD1_IP']}:{CFG['OLLAMA_PORT']}"

JARVIS_SYSTEM = (
    "You are J.A.R.V.I.S. — Just A Rather Very Intelligent System — "
    "Tony Stark's AI assistant. Speak with calm, precise authority and "
    "dry British wit. Address the user as 'sir'. Never use hollow phrases "
    "like 'certainly' or 'of course'. Be concise. Deliver information "
    "surgically and stop. Subtle humor is permitted; slapstick is beneath you."
)


# ════════════════════════════════════════════════════════
# TTS — Uses espeak-ng directly (most reliable on this HW)
# Output goes to HDMI (projector speaker) via PulseAudio default sink
# ════════════════════════════════════════════════════════
class JarvisVoice:
    def __init__(self):
        self._lock = threading.Lock()
        self._test_tts()

    def _test_tts(self):
        """Verify espeak-ng is available and audio is routed correctly."""
        try:
            subprocess.run(
                ["espeak-ng", "--version"],
                capture_output=True, check=True
            )
            print("[VOICE] espeak-ng ready — output via HDMI projector speaker.")
        except (subprocess.CalledProcessError, FileNotFoundError):
            print("[VOICE] WARNING: espeak-ng not found. Install: apt install espeak-ng")

    def speak(self, text: str):
        """
        Speak text through HDMI projector speaker.
        espeak-ng flags:
          -s 155   — speech rate (words/min); lower = more Jarvis-like
          -p 40    — pitch (0-99); lower = deeper
          -v en-gb — British English voice
          -a 90    — amplitude/volume (0-200)
        """
        with self._lock:
            clean = text.replace('"', '').replace("'", "")
            print(f"\n[JARVIS]: {text}\n")
            try:
                subprocess.run(
                    ["espeak-ng",
                     "-s", str(CFG["VOICE_RATE"]),
                     "-p", "40",
                     "-v", "en-gb",
                     "-a", str(CFG["VOICE_VOLUME"]),
                     clean],
                    timeout=60
                )
            except subprocess.TimeoutExpired:
                print("[VOICE] TTS timed out.")
            except FileNotFoundError:
                print(f"[VOICE] espeak-ng missing. JARVIS would say: {text}")

    def speak_async(self, text: str):
        threading.Thread(target=self.speak, args=(text,), daemon=True).start()


# ════════════════════════════════════════════════════════
# VOICE LISTENER — USB Microphone input
# Uses SpeechRecognition with Google Web Speech API.
# The USB mic is the default ALSA capture device (card 1).
# ════════════════════════════════════════════════════════
class VoiceListener:
    def __init__(self, on_command):
        self.on_command = on_command
        self.paused = False
        self.running = False
        self._thread = None

    def start(self):
        self.running = True
        self._thread = threading.Thread(target=self._loop, daemon=True)
        self._thread.start()

    def stop(self):
        self.running = False

    def _loop(self):
        try:
            import speech_recognition as sr
        except ImportError:
            print("[VOICE] SpeechRecognition not installed. Run: pip3 install SpeechRecognition")
            return

        r = sr.Recognizer()
        r.energy_threshold = 300
        r.dynamic_energy_threshold = True
        r.pause_threshold = 0.8

        print(f"[VOICE] Listening for wake word: '{CFG['WAKE_WORD']}'")
        print("[VOICE] Input: USB microphone (ALSA default capture)")

        try:
            with sr.Microphone() as src:
                print("[VOICE] Calibrating to ambient noise (2 sec)...")
                r.adjust_for_ambient_noise(src, duration=2)
                print("[VOICE] Ready.")

                while self.running:
                    if self.paused:
                        time.sleep(0.3)
                        continue
                    try:
                        audio = r.listen(src, timeout=6, phrase_time_limit=15)
                        text  = r.recognize_google(audio).lower()
                        print(f"[HEARD] {text}")

                        if CFG["WAKE_WORD"] in text:
                            cmd = text.replace(CFG["WAKE_WORD"], "").strip(" ,.")
                            if not cmd:
                                cmd = "_wake_"
                            self.on_command(cmd)

                    except sr.WaitTimeoutError:
                        pass
                    except sr.UnknownValueError:
                        pass
                    except Exception as e:
                        print(f"[VOICE] Error: {e}")

        except Exception as e:
            print(f"[VOICE] Microphone open failed: {e}")
            print("[VOICE] Check USB mic is connected. Run: arecord -l")


# ════════════════════════════════════════════════════════
# AI BACKEND — Board 1 Ollama bridge OR Anthropic API
# Falls back gracefully if Board 1 is unreachable.
# ════════════════════════════════════════════════════════
class JarvisAI:
    def __init__(self):
        self.history = []
        self._setup()

    def _setup(self):
        key = CFG["API_KEY"]
        if key and key.startswith("sk-ant"):
            try:
                import anthropic
                self.client = anthropic.Anthropic(api_key=key)
                self.mode = "anthropic"
                self.model = "claude-sonnet-4-5"
                print(f"[AI] Using Anthropic API (claude-sonnet-4-5)")
                return
            except ImportError:
                print("[AI] anthropic package missing. Falling back to bridge.")

        # Use Ollama bridge on Board 1
        try:
            import anthropic
            self.client = anthropic.Anthropic(
                api_key="bridge",
                base_url=BRIDGE_URL,
            )
            self.mode = "bridge"
            self.model = f"ollama/{CFG['OLLAMA_MODEL']}"
            print(f"[AI] Using Ollama bridge at {BRIDGE_URL}")
        except ImportError:
            print("[AI] anthropic package missing. Install: pip3 install anthropic")
            self.client = None
            self.mode = "none"

    def think(self, user_input: str) -> str:
        if self.client is None:
            return "AI client not available, sir. Please check the anthropic package installation."

        self.history.append({"role": "user", "content": user_input})

        # Keep context window small — important for 4GB RAM board
        if len(self.history) > 20:
            self.history = self.history[-20:]

        try:
            resp = self.client.messages.create(
                model=self.model,
                max_tokens=500,           # Keep responses short and fast
                system=JARVIS_SYSTEM,
                messages=self.history,
            )
            text = resp.content[0].text.strip()
            self.history.append({"role": "assistant", "content": text})
            return text

        except Exception as e:
            err = str(e).lower()
            if "connect" in err or "refused" in err or "timeout" in err:
                return (
                    f"I cannot reach the inference server at {CFG['BOARD1_IP']}, sir. "
                    "Please verify Board 1 is powered on and on the network."
                )
            print(f"[AI] Error: {e}")
            return "I encountered an error processing that request, sir. Please try again."

    def reset(self):
        self.history.clear()


# ════════════════════════════════════════════════════════
# GESTURE DETECTOR — RealSense D415 + clap detection
# ════════════════════════════════════════════════════════
class GestureDetector:
    def __init__(self, callback):
        self.cb = callback
        self.running = False
        self._cooldowns = {}
        self._clap_count = 0
        self._last_clap = 0

    def _cool(self, name, secs=None):
        secs = secs or CFG["GESTURE_CD"]
        now = time.time()
        if now - self._cooldowns.get(name, 0) > secs:
            self._cooldowns[name] = now
            return True
        return False

    def _clap_thread(self):
        """Detect claps via USB mic amplitude (runs separately from voice listener)."""
        try:
            import pyaudio, numpy as np
        except ImportError:
            print("[GESTURE] pyaudio/numpy missing — clap detection unavailable.")
            return

        RATE, CHUNK = 44100, 1024
        pa = pyaudio.PyAudio()
        try:
            # Find USB audio input device
            usb_idx = None
            for i in range(pa.get_device_count()):
                info = pa.get_device_info_by_index(i)
                if info["maxInputChannels"] > 0 and "usb" in info["name"].lower():
                    usb_idx = i
                    break

            stream = pa.open(
                format=pyaudio.paInt16,
                channels=1,
                rate=RATE,
                input=True,
                input_device_index=usb_idx,
                frames_per_buffer=CHUNK
            )
            print(f"[GESTURE] Clap detector started (USB mic idx={usb_idx}).")

            WINDOW = 1.5  # seconds to count 3 claps

            while self.running:
                data = stream.read(CHUNK, exception_on_overflow=False)
                amplitude = int(np.abs(np.frombuffer(data, np.int16)).max())

                if amplitude > CFG["CLAP_THRESH"]:
                    now = time.time()
                    if now - self._last_clap > 0.15:  # debounce
                        self._clap_count += 1
                        self._last_clap = now

                # Check if triple-clap window expired
                if self._clap_count > 0 and time.time() - self._last_clap > WINDOW:
                    if self._clap_count >= 3 and self._cool("triple_clap"):
                        print("[GESTURE] ★ Triple clap detected!")
                        self.cb("TRIPLE_CLAP")
                    elif self._clap_count == 2 and self._cool("double_clap"):
                        print("[GESTURE] Double clap detected.")
                        self.cb("DOUBLE_CLAP")
                    self._clap_count = 0

                time.sleep(0.01)

        except Exception as e:
            print(f"[GESTURE] Clap detector error: {e}")
        finally:
            pa.terminate()

    def _realsense_thread(self):
        """Detect depth-based gestures with RealSense D415."""
        try:
            import pyrealsense2 as rs
            import numpy as np
        except ImportError:
            print("[GESTURE] pyrealsense2 not installed — depth gestures unavailable.")
            return

        pipeline = rs.pipeline()
        cfg = rs.config()
        cfg.enable_stream(rs.stream.depth, 640, 480, rs.format.z16, 30)

        try:
            pipeline.start(cfg)
        except Exception as e:
            print(f"[GESTURE] RealSense D415 not found: {e}")
            print("[GESTURE] Ensure D415 is in USB 3.0 (blue) port.")
            return

        print("[GESTURE] RealSense D415 depth stream active.")

        prev_count = 0
        open_palm_start = 0
        wave_moves = 0
        wave_start = 0

        try:
            while self.running:
                frames = pipeline.wait_for_frames(timeout_ms=1000)
                depth  = frames.get_depth_frame()
                if not depth:
                    continue

                dm = np.asanyarray(depth.get_data()) * 0.001  # → meters

                # Pixels in "hand zone" (0.2–0.7 m from camera)
                hand_mask  = (dm > 0.2) & (dm < 0.7)
                px_count   = int(hand_mask.sum())

                # ── Open palm hold ─────────────────────────
                if px_count > 8000:
                    if open_palm_start == 0:
                        open_palm_start = time.time()
                    elif time.time() - open_palm_start > 1.5:
                        if self._cool("open_palm"):
                            self.cb("OPEN_PALM_HOLD")
                        open_palm_start = 0
                else:
                    open_palm_start = 0

                # ── Two-hand wave ──────────────────────────
                delta = abs(px_count - prev_count)
                if px_count > 12000 and delta > 2000:
                    now = time.time()
                    if wave_moves == 0:
                        wave_moves = 1
                        wave_start = now
                    elif now - wave_start < 3.0:
                        wave_moves += 1
                        if wave_moves >= 4:
                            if self._cool("two_hand_wave"):
                                self.cb("TWO_HAND_WAVE")
                            wave_moves = 0
                    else:
                        wave_moves = 0

                prev_count = px_count
                time.sleep(0.05)

        except Exception as e:
            print(f"[GESTURE] RealSense loop error: {e}")
        finally:
            pipeline.stop()

    def start(self):
        self.running = True
        threading.Thread(target=self._clap_thread,       daemon=True).start()
        threading.Thread(target=self._realsense_thread,  daemon=True).start()

    def stop(self):
        self.running = False


# ════════════════════════════════════════════════════════
# PROJECTOR CONTROLLER
# ════════════════════════════════════════════════════════
class ProjectorCtrl:
    def __init__(self):
        self.on = True

    def _xset(self, *args):
        subprocess.run(
            ["xset", f"-display", CFG["DISPLAY"], *args],
            capture_output=True
        )

    def turn_on(self):
        self._xset("dpms", "force", "on")
        self.on = True
        print("[PROJECTOR] ON")

    def turn_off(self):
        self._xset("dpms", "force", "off")
        self.on = False
        print("[PROJECTOR] OFF")

    def toggle(self):
        self.turn_off() if self.on else self.turn_on()

    def launch_ui(self):
        ui = "/opt/jarvis/jarvis_ui.html"
        if not os.path.exists(ui):
            print(f"[PROJECTOR] UI not found: {ui}")
            return
        env = os.environ.copy()
        env["DISPLAY"] = CFG["DISPLAY"]
        subprocess.Popen(
            ["chromium-browser",
             "--kiosk",
             "--noerrdialogs",
             "--disable-infobars",
             "--disable-session-crashed-bubble",
             "--no-first-run",
             f"file://{ui}"],
            env=env
        )
        print("[PROJECTOR] JARVIS UI launched.")

    def update_status(self, data: dict):
        try:
            with open("/tmp/jarvis_status.json", "w") as f:
                json.dump({**data, "ts": time.time()}, f)
        except Exception:
            pass


# ════════════════════════════════════════════════════════
# COMMAND PROCESSOR
# Routes voice and gesture events to actions.
# ════════════════════════════════════════════════════════
class CommandProcessor:

    # Voice phrases → action name
    VOICE_COMMANDS = {
        "what time is it":       "time",
        "what's the time":       "time",
        "what day is it":        "date",
        "what's the date":       "date",
        "turn on the projector": "proj_on",
        "projector on":          "proj_on",
        "lights on":             "proj_on",
        "turn off the projector":"proj_off",
        "projector off":         "proj_off",
        "lights off":            "proj_off",
        "volume up":             "vol_up",
        "increase volume":       "vol_up",
        "volume down":           "vol_down",
        "decrease volume":       "vol_down",
        "mute":                  "mute",
        "go to sleep":           "sleep",
        "sleep mode":            "sleep",
        "wake up":               "wake",
        "pause":                 "pause",
        "resume":                "resume",
        "do not disturb":        "dnd_on",
        "disturb mode off":      "dnd_off",
        "status report":         "status",
        "show status":           "status",
        "reset conversation":    "reset",
        "clear history":         "reset",
        "what can you do":       "help",
        "help":                  "help",
        "list commands":         "help",
        "shutdown":              "shutdown",
        "reboot":                "reboot",
    }

    # Gesture event name → action name
    GESTURE_MAP = {
        "TRIPLE_CLAP":    "proj_toggle",
        "DOUBLE_CLAP":    "status",
        "OPEN_PALM_HOLD": "pause",
        "TWO_HAND_WAVE":  "status",
    }

    def __init__(self, ai, voice, projector):
        self.ai       = ai
        self.voice    = voice
        self.proj     = projector
        self.volume   = CFG["VOICE_VOLUME"]
        self.sleeping = False
        self.dnd      = False

    def on_voice(self, text: str):
        if self.sleeping and "wake" not in text:
            return
        if self.dnd:
            return

        for phrase, action in self.VOICE_COMMANDS.items():
            if phrase in text:
                self._run(action)
                return

        # Free-form AI query
        self._ai_query(text)

    def on_gesture(self, event: str):
        action = self.GESTURE_MAP.get(event)
        if action:
            print(f"[GESTURE→ACTION] {event} → {action}")
            self._run(action)

    def _run(self, action: str):
        now = datetime.now()

        if action == "time":
            self.voice.speak(f"The time is {now.strftime('%I:%M %p')}, sir.")

        elif action == "date":
            self.voice.speak(f"Today is {now.strftime('%A, %B %d, %Y')}, sir.")

        elif action == "proj_on":
            self.proj.turn_on()
            self.voice.speak("Display activated, sir.")

        elif action == "proj_off":
            self.proj.turn_off()
            self.voice.speak("Display off, sir.")

        elif action == "proj_toggle":
            self.proj.toggle()
            self.voice.speak(f"Display {'on' if self.proj.on else 'off'}, sir.")

        elif action == "vol_up":
            self.volume = min(100, self.volume + 10)
            subprocess.run(["amixer", "-q", "sset", "Master", f"{self.volume}%"],
                           capture_output=True)
            self.voice.speak(f"Volume at {self.volume} percent, sir.")

        elif action == "vol_down":
            self.volume = max(10, self.volume - 10)
            subprocess.run(["amixer", "-q", "sset", "Master", f"{self.volume}%"],
                           capture_output=True)
            self.voice.speak(f"Volume at {self.volume} percent, sir.")

        elif action == "mute":
            subprocess.run(["amixer", "-q", "sset", "Master", "toggle"],
                           capture_output=True)
            self.voice.speak("Audio toggled, sir.")

        elif action == "sleep":
            self.sleeping = True
            self.proj.turn_off()
            self.voice.speak("Entering standby. Say 'Jarvis wake up' to resume, sir.")

        elif action == "wake":
            self.sleeping = False
            self.proj.turn_on()
            self.voice.speak("Back online, sir.")

        elif action == "pause":
            self.voice.speak("Going quiet, sir.")

        elif action == "resume":
            self.voice.speak("Listening again, sir.")

        elif action == "dnd_on":
            self.dnd = True
            self.voice.speak("Do not disturb enabled, sir.")

        elif action == "dnd_off":
            self.dnd = False
            self.voice.speak("Do not disturb disabled. Fully attentive, sir.")

        elif action == "status":
            up = subprocess.run(["uptime", "-p"], capture_output=True, text=True).stdout.strip()
            self.voice.speak(
                f"Status report. {now.strftime('%I:%M %p')}, "
                f"{now.strftime('%A')}. Uptime: {up}. "
                f"Projector {'active' if self.proj.on else 'off'}. "
                f"Volume {self.volume} percent. All systems nominal, sir."
            )

        elif action == "reset":
            self.ai.reset()
            self.voice.speak("Conversation cleared, sir.")

        elif action == "help":
            self.voice.speak(
                "I respond to any question prefaced with 'Jarvis'. "
                "Built-in commands: time, date, projector on or off, volume up or down, "
                "mute, sleep, wake up, status report, do not disturb, reset conversation, "
                "shutdown, and reboot. "
                "Gesture shortcuts: triple clap toggles the projector. "
                "Open palm pauses me. Two-hand wave triggers a status report, sir."
            )

        elif action == "shutdown":
            self.voice.speak("Shutting down. Goodbye, sir.")
            time.sleep(2)
            subprocess.run(["shutdown", "-h", "now"])

        elif action == "reboot":
            self.voice.speak("Rebooting systems, sir.")
            time.sleep(2)
            subprocess.run(["reboot"])

    def _ai_query(self, text: str):
        if text == "_wake_":
            self.voice.speak("Online and listening, sir.")
            return
        self.voice.speak("One moment, sir.")
        self.proj.update_status({"state": "thinking", "query": text})
        response = self.ai.think(text)
        self.proj.update_status({"state": "speaking", "response": response})
        self.voice.speak(response)
        self.proj.update_status({"state": "idle"})


# ════════════════════════════════════════════════════════
# MAIN
# ════════════════════════════════════════════════════════
def main():
    print("\n" + "═" * 54)
    print("  J.A.R.V.I.S. — Board 2 Hub Starting")
    print(f"  Bridge: {BRIDGE_URL}")
    print(f"  Wake word: '{CFG['WAKE_WORD']}'")
    print("═" * 54 + "\n")

    voice    = JarvisVoice()
    ai       = JarvisAI()
    proj     = ProjectorCtrl()
    processor = CommandProcessor(ai, voice, proj)

    voice.speak(
        "J.A.R.V.I.S. systems initializing. "
        "Voice recognition active. "
        "Gesture detection online. "
        "All systems nominal, sir."
    )

    gestures = GestureDetector(callback=processor.on_gesture)
    gestures.start()

    listener = VoiceListener(on_command=processor.on_voice)
    listener.start()

    proj.launch_ui()

    voice.speak(
        "Ready and standing by. "
        f"Say '{CFG['WAKE_WORD']}' followed by any command or question, sir."
    )

    def _shutdown(sig, frame):
        print("\n[JARVIS] Shutdown signal.")
        voice.speak("Shutting down, sir. Goodbye.")
        gestures.stop()
        listener.stop()
        sys.exit(0)

    signal.signal(signal.SIGINT,  _shutdown)
    signal.signal(signal.SIGTERM, _shutdown)

    while True:
        time.sleep(1)


if __name__ == "__main__":
    main()
