#!/usr/bin/env python3
"""conn_retest.py — re-test outbound SSH (port 22) and Hugging Face reachability."""
import socket
import urllib.request

# --- 1. Outbound TCP 22 with real SSH banner handshake (github.com as reference) ---
def test_ssh(host):
    try:
        s = socket.create_connection((host, 22), timeout=10)
        banner = s.recv(64).decode(errors="replace").strip()
        s.close()
        print(f"[SSH] {host}:22 OPEN — banner: {banner}")
        return True
    except Exception as e:
        print(f"[SSH] {host}:22 FAILED — {type(e).__name__}: {e}")
        return False

# --- 2. Hugging Face reachability (was HTTP 429 pre-crash) ---
def test_hf():
    for url in ("https://huggingface.co/api/models/incoai/Inkling-2-Mini-DFlash2",
                "https://huggingface.co"):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "ciru-deploy-check/1.0"})
            with urllib.request.urlopen(req, timeout=15) as r:
                print(f"[HF ] {url} -> HTTP {r.status}")
                return True
        except urllib.error.HTTPError as e:
            print(f"[HF ] {url} -> HTTP {e.code} ({e.reason})")
            return e.code < 500
        except Exception as e:
            print(f"[HF ] {url} -> {type(e).__name__}: {e}")
            return False
    return False

# --- 3. Control endpoints that were previously OK ---
def test_plain(url):
    try:
        req = urllib.request.Request(url, headers={"User-Agent": "ciru-deploy-check/1.0"})
        with urllib.request.urlopen(req, timeout=15) as r:
            print(f"[NET] {url} -> HTTP {r.status}")
    except urllib.error.HTTPError as e:
        print(f"[NET] {url} -> HTTP {e.code} (reachable)")
    except Exception as e:
        print(f"[NET] {url} -> {type(e).__name__}: {e}")

if __name__ == "__main__":
    print("== connectivity re-test", __import__("datetime").datetime.utcnow().isoformat() + "Z ==")
    test_ssh("github.com")
    test_hf()
    test_plain("https://registry-1.docker.io/v2/")
    test_plain("https://codeload.github.com/ciru-ai/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV/tar.gz/refs/heads/main")
