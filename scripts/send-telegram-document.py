#!/usr/bin/env python3
import json
import mimetypes
import os
import pathlib
import sys
import urllib.error
import urllib.request
import uuid


def main():
    if len(sys.argv) != 3:
        raise SystemExit("usage: send-telegram-document.py APK_PATH CAPTION")

    token = os.environ.get("TELEGRAM_BOT_TOKEN")
    chat_id = os.environ.get("TELEGRAM_CHAT_ID")
    if not token or not chat_id:
        raise SystemExit("Telegram bot token or chat ID is missing")

    apk_path = pathlib.Path(sys.argv[1])
    caption = sys.argv[2]
    boundary = "----ksunext-" + uuid.uuid4().hex
    body = bytearray()

    def add_field(name, value):
        body.extend(f"--{boundary}\r\n".encode())
        body.extend(f'Content-Disposition: form-data; name="{name}"\r\n\r\n'.encode())
        body.extend(str(value).encode())
        body.extend(b"\r\n")

    add_field("chat_id", chat_id)
    add_field("caption", caption)
    filename = apk_path.name.replace('"', "_")
    content_type = mimetypes.guess_type(filename)[0] or "application/octet-stream"
    body.extend(f"--{boundary}\r\n".encode())
    body.extend(
        f'Content-Disposition: form-data; name="document"; filename="{filename}"\r\n'.encode()
    )
    body.extend(f"Content-Type: {content_type}\r\n\r\n".encode())
    body.extend(apk_path.read_bytes())
    body.extend(f"\r\n--{boundary}--\r\n".encode())

    url = f"https://api.telegram.org/bot{token}/sendDocument"
    request = urllib.request.Request(
        url,
        data=body,
        headers={"Content-Type": f"multipart/form-data; boundary={boundary}"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(request, timeout=180) as response:
            result = json.load(response)
    except urllib.error.HTTPError as error:
        try:
            result = json.loads(error.read())
        except Exception:
            print(f"Telegram HTTP error {error.code}", file=sys.stderr)
            raise

    if not result.get("ok"):
        raise SystemExit(
            "Telegram rejected the upload: "
            + str(result.get("description", "unknown error"))
        )
    print("Telegram accepted the Manager APK")


if __name__ == "__main__":
    main()
