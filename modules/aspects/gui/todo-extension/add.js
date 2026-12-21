"use strict";

const { showHUD, showToast, Toast } = require("@vicinae/api");
const { closeMainWindow } = require("@raycast/api");
const { execFile } = require("node:child_process");
const { promisify } = require("node:util");

const execFileAsync = promisify(execFile);
const todo = "@todoExe@";

function getArguments(props) {
  const args = props?.arguments ?? {};
  return {
    task: String(args.task ?? "").trim(),
    due: String(args.due ?? "").trim(),
  };
}

async function main(props) {
  const { task, due } = getArguments(props);

  if (!task) {
    await showToast({
      style: Toast.Style.Failure,
      title: "Task required",
      message: "Enter a task to create.",
    });
    return;
  }

  const toast = await showToast({
    style: Toast.Style.Animated,
    title: "Creating task...",
  });
  try {
    await execFileAsync(todo, due ? [task, due] : [task], { timeout: 35_000 });
  } catch (error) {
    const message =
      error?.stderr?.trim() ||
      error?.stdout?.trim() ||
      error?.message ||
      String(error);

    toast.title = "Failed to create task";
    toast.message = message;
    toast.style = Toast.Style.Failure;
    return;
  }

  if (typeof showHUD === "function") {
    await toast.hide();
    await showHUD("Task created");
  } else {
    toast.title = "Task created";
    toast.message = due ? task + " - " + due : task;
    toast.style = Toast.Style.Success;
    await new Promise((resolve) => setTimeout(resolve, 1500));
    await closeMainWindow();
  }
}

module.exports = { default: main };
