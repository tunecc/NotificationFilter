<comet-ambient-resume>
<!-- Managed by Comet. Edits inside this block may be replaced by comet init/update. -->
<!-- Contract: comet.resume_probe.v2 -->

## Comet Ambient Resume

In this repository, before starting work that may need code changes or investigation, reuse a valid continuation identifying the original workflow, change and execution workspace when a Comet workflow may already be active. Preserve the platform session start directory and current action across compaction and handoffs.
- Without a valid continuation, substitute the platform-provided session start directory in `comet resume-probe "<agent-session-start-directory>" --stdin --json` and pass the original request on stdin. Use `comet resume-probe . --stdin --json` only after verifying the tool is still in that directory. If it is unavailable, do not guess or scan other repositories. Report a missing directory for explicit recovery requests and handle ordinary tasks normally.
- Use the returned `projectRoot` for configuration and change lookup. Run the original command in `resume.projectRoot` or the workspace specified by the current Runtime. Editing, compiling or running Git in a child repository preserves the original project.

- If the user explicitly invokes any Comet Skill through the host (for example, `@comet`, `/comet`, `@comet-native`, or `/comet-hotfix`), that explicit invocation takes precedence over this resume protocol; do not run the resume probe, and enter the invoked Skill directly.
- If the user explicitly invokes a non-Comet skill or slash command through the host, the task intent is already explicit in that invocation: do not run the resume probe, and execute the invoked skill directly.
- If you are already inside a Comet flow (including while waiting for the user to answer a question you asked in that flow), do not run the resume probe; treat replies such as option picks as continuation of the current change and proceed directly with the chosen option.
- Trust only the returned `workflow`, `skill`, and `entrySource` when choosing the workflow. Do not scan or switch to the other workflow.
- For `auto_resume`, name the selected change and enter the permanent entry in `nextCommand`. Use the worktree and next step in `resume`. Query status if you need more detail about the current action.
- For `ask_user`, use `resume.question` and its choices when available. Call the matching single-select, multi-select, or business approval card exposed in the session. Use single-select to confirm whether to resume one candidate. Use text only if the question has no matching tool. Wait for the actual reply before continuing.
- `reasonCode: ambient-resume-confirmation-required` means a related change was found, but this session has not confirmed entry. Show its name and phase and ask whether this request should continue that workflow. After confirmation, load the returned `skill` directly without scanning again. If declined, handle the ordinary request while preserving the original change, selection, approvals, and phase write constraints.
- If the current request did not explicitly invoke a Comet Skill and the probe returns `out_of_scope` or `none`, do not enter the Comet workflow.
- An `out_of_scope` or `none` result only means do not enter the Comet workflow for this new request; it never pauses or exits a Comet flow that is already in progress.
- If configuration or state is invalid and `nextCommand` is absent, stop and report the reason; do not guess another workflow.
- Never attach unrelated work merely because an active change exists. The Native entry inspects uncommitted work; the probe does not attribute it automatically.
</comet-ambient-resume>
