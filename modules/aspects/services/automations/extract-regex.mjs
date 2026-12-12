import { readFileSync } from "node:fs";

const spec = JSON.parse(readFileSync(process.argv[2], "utf8"));
const body = readFileSync(0, "utf8");
let matched = false;
for (const pattern of spec.patterns ?? [spec.pattern]) {
  if (typeof pattern !== "string" || !pattern) throw new Error("Missing pattern");
  const value = new RegExp(pattern, spec.flags ?? "i").exec(body)?.[spec.group ?? 1];
  if (value !== undefined) {
    console.log(value.trim());
    matched = true;
    break;
  }
}
if (!matched) throw new Error("No matching value");
