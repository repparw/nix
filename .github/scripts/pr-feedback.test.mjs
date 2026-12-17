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
