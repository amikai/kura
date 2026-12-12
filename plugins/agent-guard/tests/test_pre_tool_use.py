"""Decisions of hooks/pre_tool_use.py, run the way hooks/hooks.json starts it.

Ported from the home-manager agent-guard suite (tests/lib/agent_guard.py).
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import agent_guard_fixture as fx  # noqa: E402
from agent_guard_fixture import Fixture, hook_argv, setUpModule, tearDownModule  # noqa: E402,F401

class Prod(Fixture):
    def test_ssh_reads_pass_and_writes_ask(self):
        self.check(
            [
                ("ssh prod-deploy 'systemctl status nginx'", None),
                (
                    "ssh -o BatchMode=yes prod-platform 'hostname; ip -4 -o addr show'",
                    None,
                ),
                ("ssh prod-x 'cat /etc/os-release 2>/dev/null | head -n 3'", None),
                ("ssh prod-x '. /etc/os-release; echo $PRETTY_NAME'", None),
                ("ssh prod-x 'docker ps; docker logs api --tail 20'", None),
                ("ssh prod-deploy 'docker restart api'", "ask"),
                (
                    "ssh prod-deploy 'gcloud compute security-policies rules create 1'",
                    "ask",
                ),
                ("ssh prod-x 'echo hi > /etc/motd'", "ask"),
                ("ssh prod-x 'printenv'", "ask"),
                ("ssh prod-x 'sed -i s/a/b/ /etc/x'", "ask"),
                ("ssh prod-deploy", "ask"),
                ("ssh deploy@prod-db1 'systemctl restart postgresql'", "ask"),
                ("ssh host-a 'docker restart api'", None),
                ("ssh -J prod-jump host-b 'docker restart api'", None),
                ("ssh -G prod-ldap", None),
                ("ssh prod-x 'sudo -iu app podman ps'", None),
                (
                    "ssh prod-deploy 'ssh stg-service \"sudo systemctl restart x\"'",
                    None,
                ),
                ("ssh prod-deploy 'ssh prod-db1 \"systemctl restart x\"'", "ask"),
                ("ssh prod-deploy 'ssh prod-db1 \"systemctl status x\"'", None),
                (
                    "ssh prod-deploy 'for h in stg-a stg-b; do ssh $h \"kill 1\"; done'",
                    None,
                ),
                (
                    "ssh prod-deploy 'for h in prod-a prod-b; do ssh $h \"kill 1\"; done'",
                    "ask",
                ),
                ("ssh prod-x 'curl -s -o /dev/null -w %{http_code} http://x/'", "ask"),
                ("ssh prod-x 'curl -s -o page.html http://x/'", "ask"),
                (
                    "ssh prod-x 'git -C repo tag --contains abc; git symbolic-ref HEAD'",
                    None,
                ),
                ("ssh prod-x 'git -C repo pull --ff-only'", "ask"),
                ("ssh prod-x 'mise which bun'", None),
                (
                    "ssh prod-x 'sudo -n -u postgres patronictl -c /etc/p.yml list'",
                    None,
                ),
                ("ssh prod-x 'exec patronictl -c /etc/p.yml switchover'", "ask"),
            ]
        )

    def test_ssh_stdin_scripts(self):
        self.check(
            [
                ("ssh prod-x bash -s <<'EOF'\nsystemctl status x\nuptime\nEOF", None),
                ("ssh prod-x bash -s <<'EOF'\nsystemctl restart x\nEOF", "ask"),
                ("ssh prod-x bash -s < deploy.sh", "ask"),
                ("ssh prod-x 'bash -c \"kill 1\"'", "ask"),
            ]
        )

    def test_loop_hosts_resolve_from_static_words(self):
        self.check(
            [
                ("for h in prod-a prod-b; do ssh \"$h\" 'kill 1'; done", "ask"),
                ('for h in prod-a prod-b; do ssh "$h" uptime; done', None),
                ("for h in host-a host-b; do ssh \"$h\" 'kill 1'; done", None),
            ]
        )

    def test_copies_and_arguments(self):
        self.check(
            [
                ("scp app.tar prod-deploy:/opt/", "ask"),
                ("scp prod-deploy:/var/log/x.log .", None),
                ("rsync -av dist/ deploy@prod-web:/srv/", "ask"),
                ("DEPLOY_ENV=prod ./deploy.sh", "ask"),
                ("./deploy.sh --env prod", "ask"),
                ("./deploy.sh --env=production", "ask"),
                ("./deploy.sh --env stg", None),
                ("mise run deploy:prod", "ask"),
                ("make deploy-prod", "ask"),
                ("npm run build:prod", None),
            ]
        )

    def test_mcp(self):
        cases = [
            ("mcp__example-mcp-prod__draft_project_config", "ask"),
            ("mcp__example-mcp-prod__list_projects", None),
            ("mcp__example-mcp-prod__get_status", None),
            ("mcp__gws-gmail__send_message", None),
            ("Read", None),
        ]
        for tool, expected in cases:
            with self.subTest(tool=tool):
                self.assertEqual(self.decision("", tool=tool), expected)


class Cloud(Fixture):
    def test_mutations_ask_and_reads_pass(self):
        self.check(
            [
                ("gcloud compute firewall-rules describe x", None),
                ("gcloud compute instances describe create-vm", None),
                ("gcloud compute firewall-rules create x --allow tcp:22", "ask"),
                ("gcloud run deploy api --image x", "ask"),
                ("gcloud compute ssh prod-x", "ask"),
                ("terraform plan", None),
                ("terraform -chdir=infra apply -auto-approve", "ask"),
                ("tofu destroy", "ask"),
                ("terraform state rm aws_instance.x", "ask"),
                ("cf email-routing rules create --zone x", "ask"),
                ("cf zones list", None),
                ("gws tasks tasks insert --help", None),
                (
                    "aws --profile prod ec2 terminate-instances --instance-ids i-1",
                    "ask",
                ),
                ("aws s3 ls", None),
                ("aws s3 cp a s3://b/", "ask"),
                ("curl -X POST https://api.cloudflare.com/client/v4/zones", "ask"),
                ("curl -d '{}' https://compute.googleapis.com/x", "ask"),
                ("curl https://api.cloudflare.com/client/v4/zones", None),
                ("curl -X POST https://example.com/hook", None),
            ]
        )


class Installers(Fixture):
    def test_package_runners_and_new_installs_ask(self):
        self.check(
            [
                ("npx -y skills add x", "ask"),
                ("cd web && npx vitest", "ask"),
                ("env FOO=1 npx foo", "ask"),
                ("bash -c 'npx foo'", "ask"),
                ("bash <<'EOF'\nnpx foo\nEOF", "ask"),
                ("npm exec foo", "ask"),
                ("npm x foo", "ask"),
                ("pnpm dlx create-vite", "ask"),
                ("yarn dlx x", "ask"),
                ("bunx vitest", "ask"),
                ("aubx foo", "ask"),
                ("aube x foo", "ask"),
                ("npm install lodash", "ask"),
                ("npm i -g pnpm", "ask"),
                ("brew install --cask beeper", "ask"),
                ("pip install -q -e .", "ask"),
                ("python3 -m pip install requests", "ask"),
                ("uvx ruff", "ask"),
                ("cargo install ripgrep", "ask"),
                ("go install golang.org/x/tools/gopls@latest", "ask"),
                ("mise exec npm:skills@latest -- skills --version", "ask"),
                ("mise x pipx:black -- black .", "ask"),
                ("mise exec -- terraform apply", "ask"),
                ("nix shell nixpkgs#duckdb -c duckdb", "ask"),
                ("nix run nixpkgs#hello", "ask"),
                ("nix-shell -p jq", "ask"),
            ]
        )

    def test_lockfile_restores_and_ordinary_commands_pass(self):
        self.check(
            [
                ("npm ci", None),
                ("npm install", None),
                ("bun install --frozen-lockfile", None),
                ("pip install -r requirements.txt", None),
                ("uv sync", None),
                ("mise install", None),
                ("mise run test", None),
                ("nix build", None),
                ("go run ./cmd", None),
                ("ls -la", None),
                ("echo 'npx is only mentioned here'", None),
                ("git branch -D feature", None),
                ("rm -rf build", None),
            ]
        )


class Credentials(Fixture):
    def test_credential_paths_and_token_commands_ask(self):
        config = self.home / ".config/gcloud/configurations"
        self.check(
            [
                (f"cat {config}/config_default", "ask"),
                ("cat ~/.config/gcloud/active_config", "ask"),
                ('cat "$HOME/.kube/config"', "ask"),
                ("rg -n host ~/.ssh/config ~/.ssh/config.d", None),
                ("cat ~/.ssh/id_ed25519", "ask"),
                ("rg -n host ~/.ssh/host_configuration", "ask"),
                ("gh auth token", "ask"),
                ("gcloud auth print-access-token", "ask"),
                ("security find-generic-password -s x -w", "ask"),
                ("sops -d secrets.yaml", "ask"),
                ("gh pr view 1", None),
                ("cat ~/.config/git/config", None),
                ("imp-permit --session s --repo /r .imp.toml", "ask"),
            ]
        )


class Switches(Fixture):
    def setUp(self):
        super().setUp()
        (self.home / ".claude").mkdir()
        (self.home / ".local/state/agent-hooks").mkdir(parents=True)

    def test_switch_writes_through_redirects_in_place_and_directories_ask(self):
        settings = "~/.claude/settings.json"
        self.check(
            [
                (f"cat <<'EOF' > {settings}\n{{}}\nEOF", "ask"),
                (f"cat > {settings} <<'EOF'\n{{}}\nEOF", "ask"),
                (f"> {settings}", "ask"),
                (">> ~/.local/state/agent-hooks/dotenv-read-gate.off", "ask"),
                (f"sed -i.bak 's/a/b/' {settings}", "ask"),
                (f"sed -Ei 's/a/b/' {settings}", "ask"),
                (f"perl -i.bak -pe 's/a/b/' {settings}", "ask"),
                (f"perl -pi.orig -e 's/a/b/' {settings}", "ask"),
                ("cp /somewhere/settings.json ~/.claude/", "ask"),
                ("cp /somewhere/settings.json ~/.claude", "ask"),
                ("mv /somewhere/settings.local.json ~/.claude/", "ask"),
                ("cp -t ~/.claude /somewhere/settings.json", "ask"),
                ("cp --target-directory=~/.claude /somewhere/settings.json", "ask"),
                ("install -m 600 /x/settings.json ~/.claude/", "ask"),
                ('cp "$F" ~/.claude/', "ask"),
                # After an untracked cd a relative destination may be a .claude dir, so
                # the copied name decides. A run-time prefix with a spelled-out last
                # component still names the file; an unknown name may be settings.json.
                ("cd $T; cp $O/settings.json R/x/", "ask"),
                ('cd "$T"; cp "$F" R/x/', "ask"),
                ("cd $T; cp $O/$N R/x/", "ask"),
                ("cd $T; cp $O/ R/x/", "ask"),
                ("cd $T; cp $O/HEAD ${O}/index R/x/", None),
                ('cd "$T"; cp "$O/HEAD" R/x/', None),
                # Ordinary writes stay silent.
                ("cat <<'EOF' > notes.md\nhi\nEOF", None),
                ("> out.log", None),
                ("sed -i.bak 's/a/b/' notes.txt", None),
                ("perl -i.bak -pe 's/a/b/' notes.txt", None),
                ("cp /somewhere/notes.md ~/.claude/", None),
                ("cp -t /somewhere/backup ~/.claude/settings.json", None),
                ("cp ~/.claude/settings.json /somewhere/backup/", None),
                ("sed -n 's/a/b/p' ~/.claude/settings.json", None),
            ]
        )

    def test_exec_and_nameless_redirects_ask(self):
        settings = "~/.claude/settings.json"
        self.check(
            [
                (f"exec 3> {settings}", "ask"),
                (f"exec >{settings}", "ask"),
                # tree-sitter-bash cannot parse `<>`: left to Bashka, which denies it
                # (bashka_hooks Nested.test_invalid_ast).
                (f"exec 3<> {settings}", None),
                (f"exec 3>> {settings}; echo x >&3", "ask"),
                (f'"$EDITOR_CMD" > {settings}', "ask"),
                ("exec 3> out.log", None),
                (f"exec 3< {settings}", None),
                ("exec 2>&1", None),
                # tree-sitter-bash parses a bare assignment with a redirect as an error
                # (MISSING command name): left to Bashka, which denies it
                # (bashka_hooks Nested.test_invalid_ast).
                (f"X=1 > {settings}", None),
            ]
        )

    def test_global_state_file_follows_claude_config_dir(self):
        # Unset: Claude Code keeps its global state at $HOME/.claude.json.
        self.check_edits([("~/.claude.json", "ask"), ("~/.claude/.claude.json", "ask")])
        self.check(
            [("echo {} > ~/.claude.json", "ask"), ("cp x ~/.claude.json", "ask")]
        )
        # Set: <config>/.claude.json, and $HOME/.claude.json is an ordinary file.
        config = self.home / ".config/claude"
        config.mkdir(parents=True)
        self.env["CLAUDE_CONFIG_DIR"] = str(config)
        self.check_edits(
            [("~/.config/claude/.claude.json", "ask"), ("~/.claude.json", None)]
        )
        self.check([("echo {} > ~/.config/claude/.claude.json", "ask")])

    def test_edit_paths_normalise_like_the_tools(self):
        # Write/Edit expand a leading ~ with HOME and join a relative path to cwd.
        self.check_edits(
            [
                ("~/.claude/settings.json", "ask"),
                ("~/.claude/hooks/x.py", "ask"),
                ("~/.local/state/agent-hooks/dotenv-read-gate.off", "ask"),
                ("~/notes/../.claude/settings.local.json", "ask"),
                ("repo/.claude/settings.json", "ask"),
                ("~/notes.md", None),
                ("repo/.claude/notes.md", None),
                ("~user/.claude/notes.md", None),
            ]
        )
        self.check_edits(
            [("settings.json", "ask"), ("./hooks/x.py", "ask"), ("notes.md", None)],
            cwd=self.home / ".claude",
        )

    def test_switch_paths_compare_without_case(self):
        config = self.home / ".config/claude"
        (config / "hooks").mkdir(parents=True)
        self.env["CLAUDE_CONFIG_DIR"] = str(config)
        self.check_edits(
            [
                ("~/.config/CLAUDE/settings.json", "ask"),
                ("~/.Config/claude/settings.json", "ask"),
                ("~/.config/claude/Settings.json", "ask"),
                ("~/.config/claude/SETTINGS.LOCAL.JSON", "ask"),
                ("~/.config/claude/HOOKS/x.py", "ask"),
                ("~/.config/claude/.Claude.json", "ask"),
                (self.root / "repo/.CLAUDE/settings.json", "ask"),
                ("~/.local/state/Agent-Hooks/dotenv-read-gate.off", "ask"),
                ("~/.config/CLAUDE/notes.md", None),
                (self.root / "repo/.CLAUDE/notes.md", None),
            ]
        )
        self.check(
            [
                ("cp settings.json ~/.config/CLAUDE/", "ask"),
                ("cp Settings.json ~/.config/claude/", "ask"),
                ("echo {} > ~/.Config/claude/SETTINGS.json", "ask"),
                ("cp x.py ~/.config/claude/HOOKS/", "ask"),
                ("cp settings.json repo/.CLAUDE/", "ask"),
                ("cd ~/.config/CLAUDE && sed -i '' s/a/b/ Settings.json", "ask"),
                ("cp notes.md ~/.config/CLAUDE/", None),
                ("cp ~/.config/CLAUDE/Settings.json /somewhere/backup/", None),
            ]
        )

    def test_rsync_into_a_directory_asks_like_cp(self):
        config = self.home / ".config/claude"
        config.mkdir(parents=True)
        self.env["CLAUDE_CONFIG_DIR"] = str(config)
        self.check(
            [
                ("rsync settings.json ~/.config/claude/", "ask"),
                ("rsync -a settings.json ~/.config/claude", "ask"),
                ("rsync -avt settings.json ~/.config/claude", "ask"),
                ("rsync -a --exclude '*.bak' settings.json ~/.config/claude/", "ask"),
                ("rsync -e ssh /x/settings.local.json ~/.claude/", "ask"),
                ("rsync -a x.py ~/.config/claude/hooks/", "ask"),
                # A trailing slash copies the contents, whose names are unknown, and
                # rsync creates a missing destination for them.
                ("rsync -a build/ ~/.config/claude/", "ask"),
                ("rsync -a template/ repo/.claude", "ask"),
                ("rsync -a ./ ~/.local/state/agent-hooks", "ask"),
                ("cp -R template/ ~/.claude/", "ask"),
                ("cp -R template/. repo/.claude", "ask"),
                # Ordinary copies stay silent.
                ("rsync -a notes.md ~/.config/claude/", None),
                ("rsync -a ~/.config/claude/settings.json /somewhere/backup/", None),
                ("rsync -a build/ /somewhere/out/", None),
                ("rsync -avt --exclude settings.json src/ dist", None),
                ("rsync -e ssh notes.md host:.claude/", None),
                ("cp -R template/ repo/docs", None),
            ]
        )


class ImpPermit(Fixture):
    def test_any_mention_of_imp_permit_asks(self):
        permits = "~/.local/state/agent-hooks/imp-permits"
        self.check(
            [
                ("~/.config/agent-hooks/imp-permit --session s --repo /r c1", "ask"),
                (
                    "python3 ~/.config/agent-hooks/imp-permit --session s --repo /r c1",
                    "ask",
                ),
                (
                    (
                        "python3 -IS ~/.config/home-manager/conf.d/agent-hooks/imp_permit.py"
                        " --session s --repo /r c1"
                    ),
                    "ask",
                ),
                (
                    'p=~/.config/agent-hooks/imp-permit; "$p" --session s --repo /r c1',
                    "ask",
                ),
                ('p="$HOME/.config/agent-hooks/imp-permit"; $p --repo /r c1', "ask"),
                (
                    "echo c1 | xargs ~/.config/agent-hooks/imp-permit --session s --repo /r",
                    "ask",
                ),
                ("~/.config/agent-hooks/imp-permi? --session s --repo /r c1", "ask"),
                ("~/.config/agent-hooks/IMP-PERMIT --session s --repo /r c1", "ask"),
                ("~/.config/agent-hooks/\"imp-\"'permit' --repo /r c1", "ask"),
                (
                    'cp ~/.config/agent-hooks/imp-permit "$TMPDIR/p" && "$TMPDIR/p" --repo /r c1',
                    "ask",
                ),
                (
                    (
                        "python3 -c 'import os;open(os.path.expanduser("
                        f'"{permits}/k.json"),"w").write("{{}}")\''
                    ),
                    "ask",
                ),
                (f"python3 - <<'EOF'\nopen('{permits}/k.json', 'w')\nEOF", "ask"),
                # The gate itself, its tests and its log are not the permit.
                ("python3 -B tests/lib/imp_permit_gate_test.py", None),
                ("tail ~/.local/state/agent-hooks/imp-permit-gate.jsonl", None),
                ("ls src/*.py # imp-permit", None),
            ]
        )

    def test_globs_and_braces_that_may_expand_to_imp_permit_ask(self):
        hooks = "~/.config/agent-hooks"
        self.check(
            [
                (f"{hooks}/imp-p????t --repo /r c1", "ask"),
                (f"{hooks}/imp-p[a-z]rmit --repo /r c1", "ask"),
                (f"{hooks}/imp-pe*t --repo /r c1", "ask"),
                (f"{hooks}/i*-p*t --repo /r c1", "ask"),
                (f"{hooks}/?mp-permit --repo /r c1", "ask"),
                (f"{hooks}/IMP-P*T --repo /r c1", "ask"),
                (f"{hooks}/imp{{-,_}}permit --repo /r c1", "ask"),
                (f"{hooks}/imp-permi{{s..u}} --repo /r c1", "ask"),
                (f"{hooks}/imp-{{per,x}}mit --repo /r c1", "ask"),
                (f"{hooks}/*permit --repo /r c1", "ask"),
                (f"find {hooks} -name 'imp-p*' -exec {{}} --repo /r c1 \\;", "ask"),
                (f"find {hooks} -iname 'IMP-P*' -exec {{}} \\;", "ask"),
                ("python3 conf.d/agent-hooks/imp_p*.py --repo /r c1", "ask"),
                ("python3 conf.d/agent-hooks/imp*.py --repo /r c1", "ask"),
                ("cp k.json ~/.local/state/agent-hooks/imp-p*s/", "ask"),
                # Globs without enough of the name, the gate's own files, ordinary
                # braces and find -exec {} stay silent.
                ("ls *", None),
                ("ls src/*.py", None),
                ("rm -f *.log", None),
                ("cat i* *s *it", None),
                ("ls [a-z]* ???-??????", None),
                ("echo {a,b}.txt {1..3}", None),
                ("find . -name '*.py' -exec ruff check {} \\;", None),
                ("ls tests/lib/imp_permit_gate*", None),
                (f"ls {hooks}/imp-permit-gate*", None),
                ("python3 - <<'EOF'\nprint([x for x in a[1:3]])\nEOF", None),
                ("[[ -f imp.toml ]] && echo ok", None),
            ]
        )

    def test_globs_only_read_or_listed_pass_and_executed_ones_ask(self):
        hooks = "~/.config/agent-hooks"
        self.check(
            [
                # Arguments of a read or list tool whose output goes nowhere that runs it.
                ("ls imp*", None),
                ("ls -la conf.d/agent-hooks/imp* 2>/dev/null", None),
                ("ls ~/.local/state/agent-hooks/imp-p*s/", None),
                ("rg -n -g '*mit*' foo", None),
                ("rg -l TODO tests/lib/imp_*.py", None),
                ("grep -n def tests/lib/imp_*.py | head -n 5", None),
                ("fd -g 'imp*' conf.d", None),
                (f"find {hooks} -name 'imp-p*'", None),
                ("cat tests/lib/imp_*.py | wc -l", None),
                ("head -n 3 conf.d/agent-hooks/imp_*.py", None),
                ("ls imp* 2>&1", None),
                ("cat tests/lib/imp_*.py | sort -n | uniq -c", None),
                # Run, sourced, copied, written or fed to something that runs it.
                (f"{hooks}/imp*t --repo /r c1", "ask"),
                ("python3 tests/lib/imp_*.py", "ask"),
                ("bash conf.d/agent-hooks/imp*", "ask"),
                ("source conf.d/agent-hooks/imp*", "ask"),
                (". conf.d/agent-hooks/imp*", "ask"),
                (f"ls {hooks}/imp-p* | xargs -I{{}} {{}} --repo /r c1", "ask"),
                (f"ls {hooks}/imp-p* | sh", "ask"),
                (f'ls {hooks}/imp-p* | while read f; do "$f"; done', "ask"),
                (f"$(ls {hooks}/imp-p*) --repo /r c1", "ask"),
                (f"cat {hooks}/imp-p????t > p && python3 p --repo /r c1", "ask"),
                (f"cat {hooks}/imp-p????t | python3 - --repo /r c1", "ask"),
                (f"{{ cat {hooks}/imp-p????t; }} > p", "ask"),
                (f"cp {hooks}/imp-p????t p", "ask"),
                (f"tee {hooks}/imp-p*t < x", "ask"),
                (f"echo x > {hooks}/imp-p*t", "ask"),
                (f"fd -g 'imp-p*' {hooks} -x {{}} --repo /r c1", "ask"),
                (f"fd -g 'imp-p*' {hooks} --exec-batch python3", "ask"),
                (f"rg --pre {hooks}/imp-p????t x .", "ask"),
                (f'for f in {hooks}/imp-p*; do "$f" --repo /r c1; done', "ask"),
                (f"bash -c 'ls {hooks}/imp-p*'", "ask"),
                # A substitution inside a read tool's argument runs.
                (f"ls $({hooks}/imp-p????t --session S --repo /r c1)", "ask"),
                (f"cat <({hooks}/imp-p????t --session S --repo /r c1)", "ask"),
                (f'head -c0 "$(python3 {hooks}/imp-p????t --repo /r c1)"', "ask"),
                ("wc -l `conf.d/imp-p????t --repo /r c1`", "ask"),
                (f"wc -c ${{x:-$({hooks}/imp-p????t --repo /r c1)}}", "ask"),
                (f"grep -q x <({hooks}/imp-p????t --repo /r c1) 2>/dev/null", "ask"),
                # A copy through an fd or a filter that writes its own output file.
                ("exec 3>p; cat conf.d/imp-p????t >&3", "ask"),
                ("cat conf.d/imp-p????t | uniq - p", "ask"),
                ("cat conf.d/imp-p????t | sort -o p", "ask"),
                # A path-named or environment-steered tool may be the agent's own script.
                ("./cat conf.d/imp-p????t", "ask"),
                ("PATH=.:$PATH cat conf.d/imp-p????t", "ask"),
                ("env PATH=. cat conf.d/imp-p????t", "ask"),
                # A literal mention asks in a read position too.
                ("ls ~/.local/state/agent-hooks/imp-permits/", "ask"),
                ("rg -g 'imp-permit*' foo", "ask"),
            ]
        )

    def test_edits_to_the_permits_directory_ask_in_any_case(self):
        state = self.home / ".local/state"
        for path in (
            state / "agent-hooks/imp-permits/k.json",
            state / "Agent-Hooks/imp-permits/k.json",
            state / "agent-hooks/IMP-PERMITS/k.json",
            "~/.local/state/agent-hooks/imp-permits/k.json",
            "~/.local/state/AGENT-HOOKS/imp-permits/k.json",
        ):
            for tool in ("Write", "Edit"):
                with self.subTest(tool=tool, path=str(path)):
                    self.assertEqual(self.edit(tool, str(path)), "ask")
        self.assertIsNone(self.edit("Write", str(self.home / "notes/imp-permits.md")))


class Failures(Fixture):
    def test_missing_target_list_asks(self):
        self.targets.rename(self.targets.with_suffix(".moved"))
        self.addCleanup(self.targets.with_suffix(".moved").rename, self.targets)
        self.assertEqual(self.decision("ls"), "ask")
        self.assertEqual(self.decision("", tool="mcp__x__list"), "ask")

    def test_invalid_target_list_asks(self):
        original = self.targets.read_text()
        self.targets.write_text("ssh_hosts = [")
        self.addCleanup(self.targets.write_text, original)
        self.assertEqual(self.decision("ls"), "ask")

    def test_edit_tools_do_not_need_the_target_list(self):
        self.targets.rename(self.targets.with_suffix(".moved"))
        self.addCleanup(self.targets.with_suffix(".moved").rename, self.targets)
        self.assertIsNone(self.edit("Write", self.home / "notes.md"))

    def test_unparseable_commands_are_left_to_the_parse_failure_deny(self):
        self.assertIsNone(self.decision("echo 'unterminated"))

    def test_malformed_input_asks(self):
        result = self.run_hook("PreToolUse", None, raw=b"not json")
        self.assertEqual(result.returncode, 0)
        self.assertEqual(json.loads(result.stdout)["hookSpecificOutput"]["permissionDecision"], "ask")

    def test_missing_parser_packages_block_instead_of_passing(self):
        result = self.run_hook(
            "PreToolUse",
            {"tool_name": "Bash", "cwd": str(self.root), "tool_input": {"command": "ls"}},
            extra_env={"KURA_PYDEPS_HOME": str(self.root / "no-pydeps")},
        )
        self.assertEqual(result.returncode, 2)
        self.assertIn("--setup-pydeps", result.stderr.decode())

    def test_core_failure_inside_the_runner_still_asks(self):
        # A payload that is valid JSON but not an object reaches analyse(), which asks.
        self.assertEqual(self.decision("", payload=[1, 2]), "ask")


class OtherAgents(Fixture):
    GROK = {"GROK_PLUGIN_ROOT": "/unused"}
    CODEX = {"PLUGIN_ROOT": "/unused"}

    def grok_payload(self, command):
        return {"toolName": "run_terminal_command", "toolInput": {"command": command}, "cwd": str(self.root)}

    def test_grok_payload_is_normalised(self):
        for command, expected in (("npx -y foo", "ask"), ("ls", None), ("git worktree remove --force x", "deny")):
            with self.subTest(command=command):
                got = self.decision(None, payload=self.grok_payload(command), extra_env=self.GROK)
                self.assertEqual(got, expected)

    def test_codex_turns_ask_into_deny(self):
        payload = {"tool_name": "Bash", "cwd": str(self.root), "tool_input": {"command": "npx -y foo"}}
        output = self.hook(payload, extra_env=self.CODEX)
        data = json.loads(output)["hookSpecificOutput"]
        self.assertEqual(data["permissionDecision"], "deny")
        self.assertIn("Codex cannot ask", data["permissionDecisionReason"])
        self.assertIsNone(self.decision("ls", extra_env=self.CODEX))
        self.assertEqual(self.decision("git worktree remove --force x", extra_env=self.CODEX), "deny")

    def test_claude_ask_stays_ask(self):
        self.assertEqual(self.decision("npx -y foo"), "ask")


if __name__ == "__main__":
    unittest.main()
