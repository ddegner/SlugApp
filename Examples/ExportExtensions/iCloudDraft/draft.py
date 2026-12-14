"""Call the user's local draft-only icloud_sender MCP. Never speak to a mail server here."""
import asyncio
import json
from pathlib import Path
import re
import sys


def check(ok):
    if not ok:
        raise ValueError("Draft not confirmed")


async def invoke(client, name, args):
    response = await client.call_tool(name, args)
    check(not response.isError and isinstance(response.structuredContent, dict))
    return response.structuredContent


async def prepare(client, source, item):
    status = await invoke(client, "sender_status", {})
    check(status.get("draft_only") is True and status.get("smtp_sending_enabled") is False)
    check(source in status["allowed_from"])
    if item is None:
        return "READY"
    check(set(item) == {"requestID", "recipient", "subject", "body", "link"})
    request, address = item["requestID"], item["recipient"]
    check(re.fullmatch(r"frame-review\.[0-9a-fA-F-]{36}\.[0-9a-f]{64}", request))
    check(re.fullmatch(r"[^\s<>,;@]+@[^\s<>,;@]+\.[^\s<>,;@]+", address))
    check(re.fullmatch(r"https://[^\s]+", item["link"]) and item["link"] in item["body"].splitlines())
    args = dict(from_address=source, to=[address], cc=[], bcc=[], subject=item["subject"],
                text=item["body"], request_id=request, attachments=[])
    result = await invoke(client, "prepare_email", args)
    check(result["state"] == "DRAFT_SAVED" and result["request_id"] == request)
    check(result["draft_copy"]["matches_prepared"] is True and result["draft_copy"]["draft_flag"] is True)
    check(result["from_address"] == source and not result["bcc"] and not result["attachment_files"])
    message = result["message"]
    check(message["From"] == [source.lower()] and message["To"] == [address.lower()] and not message["Cc"])
    check(message["subject"] == item["subject"] and not message["attachments"])
    body = item["body"].replace("\r\n", "\n").replace("\r", "\n")
    check(message["bodies"] == [{"type": "text/plain", "text": body if body.endswith("\n") else body + "\n"}])
    return "DRAFT_SAVED " + request


async def run():
    from mcp import ClientSession, StdioServerParameters
    from mcp.client.stdio import stdio_client
    profile = json.loads(Path(__file__).with_name("profile.json").read_text())
    check(sys.argv[1:] in ([], ["--check"]))
    item = None if sys.argv[1:] else json.loads(sys.stdin.buffer.read(4097))
    if not sys.argv[1:]:
        check(isinstance(item, dict))
    server = StdioServerParameters(command=profile["server"], env={"PYTHONDONTWRITEBYTECODE": "1"})
    async with stdio_client(server) as streams:
        async with ClientSession(*streams) as client:
            await client.initialize()
            return await prepare(client, profile["from"], item)


if __name__ == "__main__":
    try:
        print(asyncio.run(asyncio.wait_for(run(), timeout=90)))
    except Exception:
        sys.exit("Draft not confirmed. Check iCloud Drafts.")
