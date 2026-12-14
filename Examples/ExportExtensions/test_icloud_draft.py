"""Draft adapter contract tests. No mail service, account, or network."""
from copy import deepcopy
import importlib.util
from pathlib import Path
from types import SimpleNamespace
import unittest
from unittest.mock import AsyncMock

base = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("draft", base / "iCloudDraft/draft.py")
draft = importlib.util.module_from_spec(spec)
spec.loader.exec_module(draft)


class DraftTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.source = "author@example.org"
        self.link = "https://example.org/s/abc"
        address = "recipient@example.org"
        self.form = dict(requestID="frame-review." + "1" * 36 + "." + "2" * 64, recipient=address,
                         subject="Photos", link=self.link, body="Photos\n\n" + self.link)
        self.status = dict(allowed_from=[self.source], draft_only=True, smtp_sending_enabled=False)
        self.reply = dict(request_id=self.form["requestID"], state="DRAFT_SAVED", from_address=self.source,
                          draft_copy=dict(matches_prepared=True, draft_flag=True), bcc=[], attachment_files=[],
                          message=dict(From=[self.source], To=[address], Cc=[], attachments=[], subject="Photos",
                                       bodies=[dict(type="text/plain", text=self.form["body"] + "\n")]))

    def client(self, *results):
        return SimpleNamespace(call_tool=AsyncMock(side_effect=[
            SimpleNamespace(isError=False, structuredContent=data) for data in results]))

    async def test_save(self):
        client = self.client(self.status, self.reply)
        proof = await draft.prepare(client, self.source, self.form)
        self.assertEqual(proof, "DRAFT_SAVED " + self.form["requestID"])
        calls = client.call_tool.call_args_list
        self.assertEqual([c.args[0] for c in calls], ["sender_status", "prepare_email"])
        self.assertEqual(calls[-1].args[1]["from_address"], self.source)
        self.assertEqual(calls[-1].args[1]["attachments"], [])

    async def test_check_is_read_only(self):
        client = self.client(self.status)
        self.assertEqual(await draft.prepare(client, self.source, None), "READY")
        client.call_tool.assert_called_once_with("sender_status", {})

    async def test_no_send_or_replay(self):
        for status in (dict(self.status, draft_only=False), dict(self.status, allowed_from=[])):
            client = self.client(status)
            with self.assertRaises(ValueError):
                await draft.prepare(client, self.source, self.form)
            self.assertEqual(client.call_tool.call_count, 1)
        for path, change in [(("state",), "DRAFT_MISSING"), (("draft_copy", "matches_prepared"), False),
                             (("message", "From"), []), (("message", "To"), []), (("message", "bodies"), []),
                             (("request_id",), "different"), (("bcc",), ["unknown@example.org"])]:
            response = deepcopy(self.reply)
            target = response if len(path) == 1 else response[path[0]]
            target[path[-1]] = change
            client = self.client(self.status, response)
            with self.assertRaises(ValueError):
                await draft.prepare(client, self.source, self.form)
            self.assertEqual(client.call_tool.call_count, 2)
