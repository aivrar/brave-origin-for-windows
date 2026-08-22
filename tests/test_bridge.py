import importlib.util
import pathlib
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("brave_bridge", ROOT / "bridge.py")
bridge = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(bridge)


class RedirectHtmlTests(unittest.TestCase):
    def test_prefers_the_hostname_that_reached_the_bridge(self):
        html = bridge.build_redirect_html().decode("utf-8")

        self.assertIn("window.location.hostname||'127.0.0.1'", html)
        self.assertIn(f":{bridge.APP_PORT}/", html)

    def test_keeps_the_resolved_distro_ip_as_a_nat_fallback(self):
        original = bridge.DISTRO_IP
        try:
            bridge.DISTRO_IP = "172.30.98.229"
            html = bridge.build_redirect_html().decode("utf-8")
        finally:
            bridge.DISTRO_IP = original

        self.assertIn("http://172.30.98.229:9611/", html)
        self.assertIn("tries<30", html)
        self.assertIn("window.location.replace(primary)", html)


if __name__ == "__main__":
    unittest.main()
