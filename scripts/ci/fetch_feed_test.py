#!/usr/bin/env python3
"""fetch-feed.sh against a server on this machine: what it does with each kind of answer."""
import http.server
import os
import subprocess
import tempfile
import threading
import unittest

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fetch-feed.sh")


class FetchFeed(unittest.TestCase):
    def fetch(self, answers):
        """answers: (code, body) for each request, the last one for all further ones; None cuts the line."""
        asked = []

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                answer = answers[min(len(asked), len(answers) - 1)]
                asked.append(self.path)
                if answer is None:
                    self.close_connection = True
                    return
                code, body = answer
                self.send_response(code)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *args):
                pass

        server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            with tempfile.TemporaryDirectory() as folder:
                out = os.path.join(folder, "feed.xml")
                with open(out, "w") as old:
                    old.write("old")
                env = dict(os.environ, FETCH_FEED_WAIT="0", no_proxy="127.0.0.1")
                done = subprocess.run(["/bin/bash", SCRIPT, f"http://127.0.0.1:{server.server_port}/feed.xml", out], env=env, capture_output=True, text=True)
                body = open(out, "rb").read() if os.path.exists(out) else None
                return done.returncode, body, len(asked), done.stdout
        finally:
            server.shutdown()
            server.server_close()

    def test_a_feed_is_taken(self):
        self.assertEqual(self.fetch([(200, b"<rss/>")])[:3], (0, b"<rss/>", 1))

    def test_none_is_no_fault_and_leaves_no_file(self):
        self.assertEqual(self.fetch([(404, b"Not Found")])[:3], (0, None, 1))

    def test_a_cut_line_and_a_fault_of_the_server_are_tried_again(self):
        self.assertEqual(self.fetch([None, (503, b"busy"), (200, b"<rss/>")])[:3], (0, b"<rss/>", 3))

    def test_no_answer_at_all_fails_and_leaves_no_file(self):
        code, body, asked, said = self.fetch([(500, b"oops")])
        self.assertEqual((code, body, asked), (1, None, 5))
        self.assertIn("::error::", said)

    def test_an_empty_feed_is_no_feed(self):
        self.assertEqual(self.fetch([(200, b"")])[:3], (1, None, 5))


if __name__ == "__main__":
    unittest.main()
