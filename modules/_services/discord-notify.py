"""Send or retire a fleet notification without opening a Discord gateway."""

import asyncio
import sys

from dotenv import dotenv_values
import hikari


UNKNOWN_MESSAGE = 10008


async def notify(channel, action, value):
    token = dotenv_values("/run/secrets/hermes-env", interpolate=False).get(
        "DISCORD_BOT_TOKEN"
    )
    if not token or "\n" in token or "\r" in token:
        sys.exit("discord-notify: missing or invalid DISCORD_BOT_TOKEN")

    app = hikari.impl.RESTApp(max_retries=0)
    await app.start()
    try:
        async with (
            app.acquire(token, hikari.TokenType.BOT) as client,
            asyncio.timeout(15),
        ):
            if action == "post":
                message = await client.create_message(channel, value)
                print(message.id)
            else:
                try:
                    await client.delete_message(channel, int(value))
                except hikari.NotFoundError as error:
                    if error.code != UNKNOWN_MESSAGE:
                        raise
    finally:
        await app.close()


if __name__ == "__main__":
    if len(sys.argv) != 4 or sys.argv[2] not in ("post", "delete"):
        sys.exit("usage: discord-notify post <content> | delete <message-id>")
    try:
        asyncio.run(notify(int(sys.argv[1]), sys.argv[2], sys.argv[3]))
    except hikari.HTTPResponseError as error:
        sys.exit(
            f"discord-notify: {sys.argv[2]} failed (HTTP {error.status}, code {error.code})"
        )
    except (hikari.HikariError, OSError, ValueError) as error:
        sys.exit(f"discord-notify: {sys.argv[2]} failed ({type(error).__name__})")
