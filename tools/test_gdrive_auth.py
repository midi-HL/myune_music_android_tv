import http.server
import socket
import threading
import time
import unittest
import urllib.error
import urllib.request

import gdrive_auth


class AuthorizationCallbackTests(unittest.TestCase):
    def make_server(self):
        gdrive_auth._Handler.state = 'TEST_STATE'
        return gdrive_auth._AuthorizationServer(('127.0.0.1', 0), gdrive_auth._Handler)

    def callback(self, server, query):
        errors = []

        def request():
            try:
                with urllib.request.urlopen(
                    f'http://127.0.0.1:{server.server_port}/?{query}', timeout=2
                ) as response:
                    response.read()
            except urllib.error.HTTPError as error:
                error.close()
            except Exception as error:
                errors.append(error)

        thread = threading.Thread(target=request)
        thread.start()
        return thread, errors

    def test_callback_completes_without_second_connection(self):
        server = self.make_server()
        thread, errors = self.callback(server, 'state=TEST_STATE&code=CODE')
        result = gdrive_auth._wait_for_authorization(server, timeout=1)
        thread.join(timeout=2)
        self.assertEqual(result, {'code': 'CODE'})
        self.assertEqual(errors, [])
        self.assertFalse(thread.is_alive())
        with socket.socket() as probe:
            self.assertNotEqual(probe.connect_ex(server.server_address), 0)

    def test_denied_authorization_returns_promptly(self):
        server = self.make_server()
        thread, errors = self.callback(
            server, 'state=TEST_STATE&error=access_denied'
        )
        result = gdrive_auth._wait_for_authorization(server, timeout=1)
        thread.join(timeout=2)
        self.assertEqual(result, {'error': 'access_denied'})
        self.assertEqual(errors, [])

    def test_timeout_is_total_and_closes_listener(self):
        server = self.make_server()
        started = time.monotonic()
        with self.assertRaises(TimeoutError):
            gdrive_auth._wait_for_authorization(server, timeout=0.05)
        self.assertLess(time.monotonic() - started, 1)
        with socket.socket() as probe:
            self.assertNotEqual(probe.connect_ex(server.server_address), 0)

    def test_wrong_state_does_not_complete_authorization(self):
        server = self.make_server()
        thread, errors = self.callback(server, 'state=WRONG&code=CODE')
        with self.assertRaises(TimeoutError):
            gdrive_auth._wait_for_authorization(server, timeout=0.15)
        thread.join(timeout=2)
        self.assertEqual(errors, [])
        self.assertIsNone(gdrive_auth._Handler.result)

    def test_total_timeout_closes_idle_and_incomplete_connections(self):
        for partial in (b"", b"GET /?state=TEST_STATE"):
            with self.subTest(partial=partial):
                server = self.make_server()
                accepted = threading.Event()
                original_get_request = server.get_request

                def get_request():
                    connection = original_get_request()
                    accepted.set()
                    return connection

                server.get_request = get_request
                errors = []

                def wait():
                    try:
                        gdrive_auth._wait_for_authorization(server, timeout=0.1)
                    except Exception as error:
                        errors.append(error)

                idle = socket.create_connection(server.server_address, timeout=1)
                waiter = threading.Thread(target=wait, daemon=True)
                try:
                    if partial:
                        idle.sendall(partial)
                    waiter.start()
                    self.assertTrue(accepted.wait(1), "fixture did not accept connection")
                    waiter.join(timeout=0.75)
                    ended_at_deadline = not waiter.is_alive()
                    if ended_at_deadline:
                        idle.settimeout(0.5)
                        self.assertEqual(idle.recv(1), b"", "active socket remains open")
                finally:
                    idle.close()
                    waiter.join(timeout=2)
                self.assertTrue(ended_at_deadline, "total deadline blocked in shutdown")
                self.assertEqual(len(errors), 1)
                self.assertIsInstance(errors[0], TimeoutError)

    def test_callback_succeeds_while_idle_connection_is_open(self):
        server = self.make_server()
        idle = socket.create_connection(server.server_address, timeout=1)
        results = []

        def wait():
            try:
                results.append(gdrive_auth._wait_for_authorization(server, timeout=1))
            except Exception as error:
                results.append(error)

        waiter = threading.Thread(target=wait, daemon=True)
        thread, errors = self.callback(server, "state=TEST_STATE&code=CODE")
        try:
            waiter.start()
            waiter.join(timeout=2)
            finished_with_idle_open = not waiter.is_alive()
        finally:
            idle.close()
            waiter.join(timeout=2)
            thread.join(timeout=2)
        self.assertTrue(finished_with_idle_open)
        self.assertEqual(results, [{"code": "CODE"}])
        self.assertEqual(errors, [])


if __name__ == '__main__':
    unittest.main()
