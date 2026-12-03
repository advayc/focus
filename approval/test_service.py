import hashlib
import io
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from approval import service


class ApprovalFlowTests(unittest.TestCase):
    def setUp(self):
        directory = self.enterContext(tempfile.TemporaryDirectory())
        self.token = "a" * 64
        self.enterContext(patch.dict(os.environ, {
            "FOCUS_APPROVAL_DB": str(Path(directory) / "test.sqlite3"),
            "FOCUS_DEVICE_TOKEN": self.token,
        }))
        self.clock = self.enterContext(patch.object(service.time, "time", return_value=2_000_000))
        self.mail = self.enterContext(patch.object(service, "send_email"))

    def call(self, method, path, form=b"", pair=True):
        statuses = []
        body = b"".join(service.application({
            "REQUEST_METHOD": method,
            "PATH_INFO": path,
            "HTTP_AUTHORIZATION": "Bearer " + self.token if pair else "",
            "CONTENT_LENGTH": str(len(form)),
            "CONTENT_TYPE": "application/x-www-form-urlencoded",
            "wsgi.input": io.BytesIO(form),
        }, lambda status, headers: statuses.append(status)))
        return int(statuses[0].split()[0]), body

    def new_ticket(self):
        status, body = self.call("POST", "/v1/tickets")
        self.assertEqual(status, 200)
        ticket = json.loads(body)
        return ticket, "/v1/tickets/" + ticket["id"]

    def test_link_preview_cannot_approve_and_receipt_is_bound_to_ticket(self):
        first, url = self.new_ticket()
        second, second_url = self.new_ticket()
        self.assertEqual(self.call("GET", url, pair=False)[0], 401)
        self.assertEqual(json.loads(self.call("POST", url + "/request")[1]), {"state": "pending"})
        self.assertEqual(self.call("POST", url + "/request")[0], 200)
        self.mail.assert_called_once()
        review_url = "/review/" + self.mail.call_args.args[0]
        self.assertIn(b"Approve", self.call("GET", review_url, pair=False)[1])
        self.assertEqual(json.loads(self.call("GET", url)[1]), {"state": "pending"})
        self.assertEqual(self.call("POST", review_url, b"decision=approve", pair=False)[0], 200)
        result = json.loads(self.call("GET", url)[1])
        self.assertEqual(result["state"], "approved")
        proof_hash = hashlib.sha256(result["proof"].encode()).hexdigest()
        self.assertEqual(proof_hash, first["commitment"])
        self.assertNotEqual(proof_hash, second["commitment"])
        self.assertEqual(json.loads(self.call("GET", second_url)[1]), {"state": "ready"})
        self.call("POST", review_url, b"decision=deny", pair=False)
        self.assertEqual(json.loads(self.call("GET", url)[1]), result)

    def test_deny_and_email_throttle(self):
        _, url = self.new_ticket()
        _, other_url = self.new_ticket()
        self.assertEqual(self.call("POST", url + "/request")[0], 200)
        self.assertEqual(self.call("POST", other_url + "/request")[0], 429)
        review_url = "/review/" + self.mail.call_args.args[0]
        self.call("POST", review_url, b"decision=deny", pair=False)
        self.assertEqual(json.loads(self.call("GET", url)[1]), {"state": "denied"})
        self.clock.return_value += 61
        self.assertEqual(self.call("POST", other_url + "/request")[0], 200)

    def test_expired_links_and_tickets(self):
        _, url = self.new_ticket()
        self.call("POST", url + "/request")
        review_url = "/review/" + self.mail.call_args.args[0]
        self.clock.return_value += service.EMAIL_WINDOW + 1
        self.assertEqual(self.call("POST", review_url, b"decision=approve", pair=False)[0], 404)
        self.assertEqual(json.loads(self.call("GET", url)[1]), {"state": "failed"})
        self.clock.return_value += service.TICKET_LIFETIME
        self.assertEqual(self.call("GET", url)[0], 404)


if __name__ == "__main__":
    unittest.main()
