import contextlib
import io
import unittest

import vscode_open


class ParseVscodeUriTest(unittest.TestCase):
    def test_remote_worktree_dir_with_query(self):
        uri = (
            "vscode://vscode-remote/"
            "ssh-remote+repparw%40epsilon.tail7f236c.ts.net"
            "/home/repparw/.t3/worktrees/nix/t3-e1b0432b-e3f6c6fe3644b204"
            "?windowId=_blank"
        )
        target = vscode_open.parse_vscode_uri(uri)
        self.assertEqual(
            target,
            vscode_open.RemoteTarget(
                host="repparw@epsilon.tail7f236c.ts.net",
                path="/home/repparw/.t3/worktrees/nix/t3-e1b0432b-e3f6c6fe3644b204",
            ),
        )

    def test_remote_file_with_line_and_col_and_spaces(self):
        uri = (
            "vscode://vscode-remote/ssh-remote+repparw%40epsilon.tail7f236c.ts.net"
            "/home/repparw/my%20repo/c++-app/main.cc:42:7?windowId=_blank#frag"
        )
        target = vscode_open.parse_vscode_uri(uri)
        self.assertEqual(
            target,
            vscode_open.RemoteTarget(
                host="repparw@epsilon.tail7f236c.ts.net",
                path="/home/repparw/my repo/c++-app/main.cc",
                line=42,
                col=7,
            ),
        )

    def test_remote_file_with_line_only(self):
        uri = "vscode://vscode-remote/ssh-remote+epsilon/home/repparw/file.nix:19"
        target = vscode_open.parse_vscode_uri(uri)
        self.assertEqual(
            target,
            vscode_open.RemoteTarget(
                host="epsilon", path="/home/repparw/file.nix", line=19
            ),
        )

    def test_path_with_colon_in_directory_and_line_col(self):
        uri = "vscode://file/home/repparw/dir:1/file.nix:10:5"
        target = vscode_open.parse_vscode_uri(uri)
        self.assertEqual(
            target,
            vscode_open.LocalTarget(
                path="/home/repparw/dir:1/file.nix", line=10, col=5
            ),
        )

    def test_remote_root_path(self):
        uri = "vscode://vscode-remote/ssh-remote+epsilon/"
        target = vscode_open.parse_vscode_uri(uri)
        self.assertEqual(target, vscode_open.RemoteTarget(host="epsilon", path="/"))

    def test_local_file_with_line_col_and_double_slash(self):
        uri = "vscode://file//home/repparw/my%20repo/foo.nix:10:5?windowId=_blank"
        target = vscode_open.parse_vscode_uri(uri)
        self.assertEqual(
            target,
            vscode_open.LocalTarget(
                path="/home/repparw/my repo/foo.nix", line=10, col=5
            ),
        )

    def test_local_dir_strips_trailing_slash(self):
        uri = "vscode://file/home/repparw/projects/nix/"
        target = vscode_open.parse_vscode_uri(uri)
        self.assertEqual(
            target, vscode_open.LocalTarget(path="/home/repparw/projects/nix")
        )

    def test_colon_filename_without_parent_is_not_line_suffix(self):
        uri = "vscode://file/home/repparw/:42"
        target = vscode_open.parse_vscode_uri(uri)
        self.assertEqual(target, vscode_open.LocalTarget(path="/home/repparw/:42"))

    def test_rejects_invalid_uris(self):
        invalid = [
            "https://example.com/foo",
            "vscode://unknown/foo",
            "vscode://file",
            "vscode://vscode-remote/wsl+Ubuntu/home/user",
            "vscode://vscode-remote/ssh-remote+epsilon",
            "vscode://vscode-remote/ssh-remote+-oProxyCommand=evil/tmp/a",
            "vscode://vscode-remote/ssh-remote+bad%20host/tmp/a",
            "vscode://file/home/user/bad%00file",
        ]
        for uri in invalid:
            with self.subTest(uri=uri):
                with self.assertRaises(ValueError):
                    vscode_open.parse_vscode_uri(uri)


class BuildCommandTest(unittest.TestCase):
    def test_remote_command_quotes_special_characters(self):
        target = vscode_open.RemoteTarget(
            host="repparw@epsilon.tail7f236c.ts.net",
            path="/home/repparw/dir with spaces/a'b$(id).nix",
            line=12,
            col=4,
        )
        cmd = vscode_open.build_command(
            target,
            mosh="/nix/store/mosh",
            nvim="/nix/store/nvim",
            terminal_exec="/nix/store/xdg-terminal-exec",
        )
        self.assertEqual(
            cmd[:7],
            [
                "/nix/store/xdg-terminal-exec",
                "--",
                "/nix/store/mosh",
                "--",
                "repparw@epsilon.tail7f236c.ts.net",
                "sh",
                "-lc",
            ],
        )
        remote = cmd[7]
        self.assertIn("p='/home/repparw/dir with spaces/a'\"'\"'b$(id).nix';", remote)
        self.assertIn('if [ -d "$p" ]; then cd -- "$p" && exec nvim .;', remote)
        self.assertIn("exec nvim '+call cursor(12,4)' -- \"$f\"", remote)

    def test_local_file_command(self):
        target = vscode_open.LocalTarget(
            path="/home/repparw/my repo/a.nix", line=10, col=5
        )
        cmd = vscode_open.build_command(
            target,
            nvim="/nix/store/nvim",
            terminal_exec="/nix/store/xdg-terminal-exec",
            isdir=lambda _path: False,
        )
        self.assertEqual(
            cmd,
            [
                "/nix/store/xdg-terminal-exec",
                "--dir=/home/repparw/my repo",
                "--",
                "/nix/store/nvim",
                "+call cursor(10,5)",
                "--",
                "a.nix",
            ],
        )

    def test_local_dir_command(self):
        target = vscode_open.LocalTarget(path="/home/repparw/projects/nix", line=3)
        cmd = vscode_open.build_command(
            target,
            nvim="/nix/store/nvim",
            terminal_exec="/nix/store/xdg-terminal-exec",
            isdir=lambda _path: True,
        )
        self.assertEqual(
            cmd,
            [
                "/nix/store/xdg-terminal-exec",
                "--dir=/home/repparw/projects/nix",
                "--",
                "/nix/store/nvim",
                "--",
                ".",
            ],
        )

    def test_dry_run_cli(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            rc = vscode_open.main(
                [
                    "--dry-run",
                    "vscode://vscode-remote/ssh-remote+repparw%40epsilon.tail7f236c.ts.net"
                    "/home/repparw/.t3/worktrees/nix/t3-e1b0432b-e3f6c6fe3644b204"
                    "?windowId=_blank",
                ]
            )
        self.assertEqual(rc, 0)
        self.assertIn("repparw@epsilon.tail7f236c.ts.net sh -lc", out.getvalue())


if __name__ == "__main__":
    unittest.main()
