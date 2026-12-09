#!/usr/bin/env python3
"""Seed the practice server and verify the same private content after migration."""

import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import secrets
from urllib.error import HTTPError
from urllib.request import ProxyHandler, Request, build_opener


ROOT = Path(__file__).resolve().parents[1]
DEMO = ROOT / ".local" / "demo.json"
MESSAGES = [
    "Первое сообщение в приватном канале.",
    "Проверка кириллицы и emoji 🐳.",
    "Резервная копия должна сохранить историю.",
    "Вложение и аватар должны пережить обновление.",
]


class API:
    def __init__(self, base_url):
        self.base_url = base_url.rstrip("/") + "/api/v4"
        self.token = None
        self.opener = build_opener(ProxyHandler({}))

    def request(self, path, *, payload=None, binary=False):
        headers = {}
        if self.token:
            headers["Authorization"] = f"Bearer {self.token}"
        if isinstance(payload, dict):
            headers["Content-Type"] = "application/json"
            payload = json.dumps(payload).encode()
        elif isinstance(payload, tuple):
            field, contents = payload
            boundary = secrets.token_hex(16)
            headers["Content-Type"] = f"multipart/form-data; boundary={boundary}"
            payload = (
                f"--{boundary}\r\nContent-Disposition: form-data; "
                f'name="{field}"; filename="practice.png"\r\n'
                "Content-Type: image/png\r\n\r\n"
            ).encode() + contents + f"\r\n--{boundary}--\r\n".encode()

        request = Request(self.base_url + path, data=payload, headers=headers)
        with self.opener.open(request, timeout=30) as response:
            return (response.read() if binary else json.load(response)), response.headers

    def login(self, demo):
        user, headers = self.request("/users/login", payload={
            "login_id": demo["email"], "password": demo["password"],
        })
        self.token = headers["Token"]
        return user


def digest(contents):
    return hashlib.sha256(contents).hexdigest()


def save_demo(demo):
    DEMO.parent.mkdir(mode=0o700, exist_ok=True)
    with os.fdopen(os.open(DEMO, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as saved:
        json.dump(demo, saved, ensure_ascii=False, indent=2)


def seed(api):
    demo = json.loads(DEMO.read_text()) if DEMO.exists() else {}
    if "posts" in demo:
        raise SystemExit(f"Данные демонстрации уже записаны в {DEMO}.")
    if not demo:
        demo = {"email": "practice-admin@example.test", "password": secrets.token_hex(18)}
        save_demo(demo)
    image = base64.b64decode(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYPj/HwADAgH/5ncLrgAAAABJRU5ErkJggg=="
    )
    try:
        user = api.login(demo)
    except HTTPError as error:
        if error.code not in (400, 401):
            raise
        api.request("/users", payload={
            "email": demo["email"], "username": "practice-admin", "password": demo["password"],
        })
        user = api.login(demo)
    if "system_admin" not in user["roles"].split():
        raise SystemExit("Для автоматического заполнения нужна чистая установка Mattermost.")
    api.request(f'/users/{user["id"]}/image', payload=("image", image), binary=True)
    avatar, _ = api.request(f'/users/{user["id"]}/image', binary=True)

    team, _ = api.request("/teams", payload={
        "name": "devops-practice", "display_name": "DevOps Practice", "type": "I",
    })
    channel, _ = api.request("/channels", payload={
        "team_id": team["id"], "name": "migration-check", "display_name": "Migration Check", "type": "P",
    })
    upload, _ = api.request(f'/files?channel_id={channel["id"]}', payload=("files", image))
    file_id = upload["file_infos"][0]["id"]

    demo["posts"] = {}
    for index, message in enumerate(MESSAGES):
        post, _ = api.request("/posts", payload={
            "channel_id": channel["id"], "message": message,
            "file_ids": [file_id] if index == len(MESSAGES) - 1 else [],
        })
        demo["posts"][post["id"]] = message
    demo.update(
        user_id=user["id"], team_id=team["id"], channel_id=channel["id"], file_id=file_id,
        avatar_sha256=digest(avatar), file_sha256=digest(image),
    )
    save_demo(demo)
    print(f"Созданы администратор, команда, приватный канал, {len(MESSAGES)} сообщения, аватар и вложение.")


def verify(api, expected_version):
    demo = json.loads(DEMO.read_text())
    user = api.login(demo)
    team, _ = api.request(f'/teams/{demo["team_id"]}')
    channel, _ = api.request(f'/channels/{demo["channel_id"]}')
    posts, headers = api.request(f'/channels/{demo["channel_id"]}/posts')
    avatar, _ = api.request(f'/users/{demo["user_id"]}/image', binary=True)
    attachment, _ = api.request(f'/files/{demo["file_id"]}', binary=True)
    checks = {
        "версия": headers["X-Version-Id"].split(".")[:3] == expected_version.split("."),
        "администратор": user["id"] == demo["user_id"] and "system_admin" in user["roles"].split(),
        "команда": team["name"] == "devops-practice",
        "приватный канал": channel["type"] == "P" and channel["team_id"] == team["id"],
        "сообщения": all(posts["posts"].get(post_id, {}).get("message") == message
                         for post_id, message in demo["posts"].items()),
        "аватар": digest(avatar) == demo["avatar_sha256"],
        "вложение": digest(attachment) == demo["file_sha256"]
                     and any(demo["file_id"] in post.get("file_ids", [])
                             for post in posts["posts"].values()),
    }
    failed = [name for name, passed in checks.items() if not passed]
    if failed:
        raise SystemExit("Проверка не пройдена: " + ", ".join(failed))
    print(f"Mattermost {expected_version}: администратор, приватный канал, {len(demo['posts'])} сообщения, "
          "аватар и вложение проверены через API.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=["seed", "verify"])
    parser.add_argument("--url", default="http://127.0.0.1:8065")
    parser.add_argument("--version", default="12.0.1")
    args = parser.parse_args()
    api = API(args.url)
    try:
        if args.command == "seed":
            seed(api)
        else:
            verify(api, args.version)
    except HTTPError as error:
        body = error.read()
        try:
            message = json.loads(body)["message"]
        except (ValueError, KeyError):
            message = error.reason
        raise SystemExit(f"{error.code} {error.url}: {message}") from error


if __name__ == "__main__":
    main()
