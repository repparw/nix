import unittest

from reddit_connect_proxy import is_allowed, parse_connect_request


class TestParseConnectRequest(unittest.TestCase):
    def test_parses_connect_target(self):
        self.assertEqual(
            parse_connect_request("CONNECT www.reddit.com:443 HTTP/1.1"),
            ("www.reddit.com", 443),
        )
        self.assertEqual(
            parse_connect_request("CONNECT oauth.reddit.com:443 HTTP/1.1"),
            ("oauth.reddit.com", 443),
        )

    def test_rejects_non_connect_requests(self):
        self.assertIsNone(parse_connect_request("GET http://www.reddit.com/ HTTP/1.1"))
        self.assertIsNone(parse_connect_request("POST / HTTP/1.1"))
        self.assertIsNone(parse_connect_request(""))

    def test_rejects_malformed_targets(self):
        self.assertIsNone(parse_connect_request("CONNECT www.reddit.com HTTP/1.1"))
        self.assertIsNone(parse_connect_request("CONNECT www.reddit.com:https HTTP/1.1"))


class TestAllowlist(unittest.TestCase):
    def test_allows_reddit_hosts_on_443(self):
        self.assertTrue(is_allowed("www.reddit.com", 443))
        self.assertTrue(is_allowed("oauth.reddit.com", 443))

    def test_rejects_other_hosts_and_ports(self):
        self.assertFalse(is_allowed("example.com", 443))
        self.assertFalse(is_allowed("www.reddit.com", 80))
        self.assertFalse(is_allowed("oauth.reddit.com", 8443))
        self.assertFalse(is_allowed("old.reddit.com", 443))
        self.assertFalse(is_allowed("www.reddit.com.evil.example", 443))


if __name__ == "__main__":
    unittest.main()
