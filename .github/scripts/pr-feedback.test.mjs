import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import test from 'node:test';

test('a mixed diff reports added and removed tests and annotates only new comments', () => {
  const output = execFileSync(process.execPath, ['pr-feedback.mjs'], {
    cwd: import.meta.dirname,
    encoding: 'utf8',
    env: { ...process.env, GITHUB_STEP_SUMMARY: '' },
    input: `diff --git app.nix app.nix
--- app.nix
+++ app.nix
@@ -9 +9,3 @@
-# old
+color = "#fff";
+# first
+# second
diff --git test_app.py test_app.py
--- /dev/null
+++ test_app.py
@@ -0,0 +1,2 @@
+def test_app():
+    assert app()
diff --git old.test.mjs old.test.mjs
--- old.test.mjs
+++ /dev/null
@@ -1 +0,0 @@
-test('old', run);
`,
  });
  assert.deepEqual(output.match(/^::warning file=\S+?,endLine=\d+/gm), ['::warning file=app.nix,line=10,endLine=11']);
  assert.match(output, /\+1 \/ −1.*\+2 \/ −1/);
  assert.match(output, /test_app\.py/);
});

test('context lines preserve line numbers, nix lifetimes stay intact, and escaping covers newlines', () => {
  const output = execFileSync(process.execPath, ['pr-feedback.mjs'], {
    cwd: import.meta.dirname,
    encoding: 'utf8',
    env: { ...process.env, GITHUB_STEP_SUMMARY: '' },
    input: `diff --git a/main.rs b/main.rs
--- a/main.rs
+++ b/main.rs
@@ -1,3 +1,5 @@
 fn f<'a>(x: &'a str) {
+    // don't drop this comment
     let _ = x;
 }
diff --git a/modules/checks.nix b/modules/checks.nix
--- a/modules/checks.nix
+++ b/modules/checks.nix
@@ -1 +1,2 @@
+  custom-check = pkgs.runCommand "test" {} "true";
diff --git a/README.md b/README.md
--- a/README.md
+++ b/README.md
@@ -1 +1,2 @@
+# ignored doc comment
diff --git a/.github/workflows/ci.yml b/.github/workflows/ci.yml
--- a/.github/workflows/ci.yml
+++ b/.github/workflows/ci.yml
@@ -1 +1,2 @@
+      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7
diff --git a/bad,path:name%1.nix b/bad,path:name%1.nix
--- a/bad,path:name%1.nix
+++ b/bad,path:name%1.nix
@@ -1 +1,2 @@
+# note
`,
  });
  assert.match(output, /::warning file=main\.rs,line=2,endLine=2,title=New comment::/);
  assert.match(output, /::warning file=bad%2Cpath%3Aname%251\.nix,line=1,endLine=1,title=New comment::/);
  assert.doesNotMatch(output, /README\.md/);
  assert.doesNotMatch(output, /actions\/checkout/);
  assert.match(output, /Estimated cases and checks \*\*\+1 \/ −0\*\*/);
});
