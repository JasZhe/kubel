[![MELPA](https://melpa.org/packages/kubel-badge.svg)](https://melpa.org/#/kubel)
[![abrochard](https://circleci.com/gh/abrochard/kubel.svg?style=svg)](https://app.circleci.com/pipelines/github/abrochard/kubel)

# kubel

Emacs extension for controlling Kubernetes with limited permissions.

![screenshot](screenshot.png)

You can [watch how kubel started](https://www.youtube.com/watch?v=w3krYEeqnyk) or [read about it](https://gist.github.com/abrochard/dd610fc4673593b7cbce7a0176d897de).

## Features
We now support managing pretty much any resource!

- switch context and namespace
- show any resource (pods/services/deployments/etc)
- highlight a resource by name
- copy resource name to clipboard
- show and edit resource details
- show rollout history for a resource
- delete a resource
- tail container logs (possibly with `-f` follow flag)
- copy container log command to clipboard
- port forward a pod or service to your localhost
- exec into a pod using tramp
- quick run shell-command
- discover and launch installed kubectl plugins
- scale replicas
- multiple kubel buffers, each one with different context, namespace, and resource.

## Installation

Get it from Melpa, or copy and load the `kubel.el` file.

If you want to have the evil compatibility package, get it from Melpa as well or
load the `kubel-evil.el` file.

## Setup

```elisp
(require 'kubel)
(kubel-vterm-setup) ; If you wish to have vterm as an option when using exec
```

Or if one uses `use-package`

```elisp
(use-package kubel
  :after (vterm)
  :config (kubel-vterm-setup))
```

## Usage

To list the pods in your current context and namespace, call
```
M-x kubel
```
Opening and refreshing the resource list runs asynchronously, so Emacs stays
responsive while kubectl is running. Pressing `g` again cancels the pending
refresh. Failed refreshes preserve the current table and show an error; use `$`
for details. Namespace and resource-type completion use caches with asynchronous
background updates. Some other lookups, such as container names, still run
synchronously.

Async commands show an animated indicator in the header and mode line of the
session and command output buffers, with the operation name and a count of
additional running tasks. The header indicator remains visible with custom mode
lines that hide minor modes. While a command runs, it temporarily replaces the
normal header; the original header returns when all commands finish. Header space
is reserved even when empty, so starting or stopping activity does not shift text.
This includes refreshes, deletes, applies, patches, logs, and port forwards.
The indicator stops when the command exits or is cancelled. For apply/patch,
this indicates completion of the request, not readiness of the resulting pods.
Customize `kubel-spinner-frames` to change the animation (for example,
`["|" "/" "-" "\\"]` for ASCII).

Press `C-c C-r` (or run `M-x kubel-auto-refresh-mode`) to toggle automatic refresh
for the current resource buffer. Other kubel buffers are unaffected, and cloned
sessions start with auto-refresh disabled. Each completed async refresh schedules
the next one after `kubel-auto-refresh-interval` seconds (default: 1). If the initial
request is still running, the delay begins when it finishes. Requests never
overlap, hidden buffers pause polling, and closing a buffer stops its timer.
This polls resource lists rather than opening a Kubernetes watch stream.

Press `C-c C-a` (or run `M-x kubel-toggle-all-namespaces`) to toggle listing across
all namespaces. Namespaced resources show a `NAMESPACE` column. Row actions and
marked batch actions use each resource's namespace, including when names repeat.
Cluster-scoped resources continue to show their normal columns. This requires
permission to list the chosen resource across namespaces. Press `n` to open a
specific namespace view.

To set said namespace and context, respectively call
```
M-x kubel-set-namespace
M-x kubel-set-context
```
Namespace completion opens immediately using cached names, namespace history,
and the current/default namespace. Missing or expired lists refresh in the
background; newly fetched names appear the next time you open completion.
Typing a namespace manually is always supported.

Use `C-u M-x kubel-set-namespace` (or `C-u n`) to request fresh candidates before
opening the prompt. The fetch is asynchronous, so Emacs stays responsive.
If it fails, the previous names or history remain available. The prefix argument
refreshes namespace data only, leaving resource and label caches intact.
When viewing the namespace resource list, `n` still selects the current row or
single marked namespace directly.

Namespace caches are shared by sessions using the same context, normalized
kubeconfig paths, kubectl executable, and namespace-list policy. Local working
directories do not split the cache; relative kubeconfig and executable paths are
resolved before comparing keys. Remote sessions are isolated by their TRAMP
connection identity, without opening a connection to compute the key. Namespace fetching is independent of resource auto-refresh and does not
run a permanent polling timer. Completion lists already open are not changed.
See the [customize section](#Customize) for TTL and permission settings.

To switch to showing a different resource, use the `R` command or
```
M-x kubel-set-resource
```
`R` opens resource-type completion immediately using cached discovery results,
resource history, and the current resource type (or `pods`). Missing or expired
lists refresh in the background. Newly discovered types, including CRDs, appear
on the next invocation; typing a type manually always works.

Use `C-u R` (or `C-u M-x kubel-set-resource`) to fetch fresh resource types
asynchronously before opening completion. Failed requests retain cached types
or history, and do not clear namespace or label caches. Resource discovery uses
the same normalized configuration key as namespace caching, without depending
on the current namespace or namespace-list permission policy. It runs separately
from namespace fetching and resource auto-refresh, with no permanent polling.

Quick edit also uses cached resource-type candidates; fetching individual
resource names after choosing a type still uses the existing lookup.


### Kubectl plugins

Press `P` (also in the normal and Evil help menus), or run
`M-x kubel-run-plugin`. Kubel asynchronously runs `kubectl plugin list` each
time you open the launcher, so newly installed plugins appear without restarting
Emacs. Discovery uses the same execution environment as your Kubel session:
local plugins for local sessions and remote plugins for TRAMP sessions. It does
not run plugin executables during discovery.

Choose a plugin, then enter its subcommand and arguments. For example, select
`cnpg`, then enter `destroy matrix-db 1`. The selected plugin's `--help` appears
in `*kubel-plugin-help*`. Quoted arguments (single or double quotes), empty
arguments, and backslash escapes are supported. Arguments are passed directly
as argv: shell expansion, pipelines, and redirection are not performed.

While entering arguments, scroll help without leaving the minibuffer:

| Key | Action |
| --- | --- |
| `M-n` / `M-p` | Scroll help forward/back three lines |
| `C-v` / `M-v` | Scroll help forward/back a page |

These bindings target the help window specifically, including side windows
created by Doom popup rules. Other input bindings remain available; use the
up/down arrows for argument history. Customize `kubel-plugin-arguments-map`
to change the bindings. A help header shows the scrolling shortcuts.
The help window closes when the argument prompt exits, including cancellation
with `C-g` or `abort-recursive-edit`. The help buffer remains available to reopen.

Press `TAB` in the argument prompt to request asynchronous completion. Kubel
uses kubectl's plugin completion protocol (`kubectl_complete-PLUGIN` helpers)
where available, falling back to parsing conventional command and flag names
from `--help`. The first `TAB` starts the query; press `TAB` again when it
finishes. Nested subcommands are queried on demand. Unusual help formats or
plugins without completion can always be used by typing arguments manually.
Discovery, help, and completion queries time out after
`kubel-plugin-query-timeout` seconds (default: 5).

When the plugin advertises `--context` or `--namespace` in its help, Kubel adds
those flags from the current session (or the selected row's namespace in an
all-namespaces view). Explicit scope flags take precedence. Plugins that do not
advertise these flags receive none; check the command preview rather than
assuming they use the session's scope. Set
`kubel-plugin-inherit-context-namespace` to nil to disable automatic flags.
Selectors and the all-namespaces listing toggle are never added automatically.

Kubel previews the exact command and asks for confirmation for every plugin
invocation, since plugins do not expose a standard description of destructive
operations. It then runs asynchronously with the usual activity indicator,
process log, and output buffer. Stderr is included in the output at completion,
including on success. This launcher is for noninteractive commands; commands
requiring terminal input should be run in a shell or terminal instead.

Plugin discovery does not infer resource-specific workflows: for example,
`cnpg destroy` still requires the cluster name and instance number. Kubel does
not install plugins or execute metadata queries against unselected plugins.

To programmatically open a session for a specific context/namespace/resource, call `kubel-open` from elisp

```lisp
(kubel-open "<context>" "<namespace>" "<OPTIONAL resource>")
```

Each kubel buffer will automatically be renamed using the following template:
```
*kubel session: |<context>|<namespace>|<resource>|*
```

## Shortcuts

On the kubel screen, place your cursor on a resource
```
enter => get resource details
C-u enter => describe resource
h => help popup
? => help popup
! => quick run shell-command
P => discover and run a kubectl plugin
E => quick edit any resource
g => refresh
C-c C-r => toggle automatic refresh
C-c C-a => toggle all namespaces
k => delete popup
r => see the rollout history for resource
p => port forward pod or service
l => log popup
e => exec popup
j => restart deployment using kubectl rollout restart
S => scale resource replicas
C => set context
n => set namespace
R => set resource
K => set kubectl config file
F => set output format
f => set a substring filter for resource name
M-n => jump to the next highlighted resource
M-p => jump to previous highlighted resource
m => mark item
u => unmark item
M => mark all items
U => unmark all items
c => copy popup
$ => show process buffer
s => show only resources with specified label value
```

With `kubel-evil-mode`, `g` remains a prefix (`gt` / `gT` switch tabs),
`e` / `E` keep their Evil word motions, and `$` moves to the end of the line.
Use `x` for exec, `X` for quick edit, `q` to kill the current buffer,
`C-c C-g` to refresh, and `C-c C-p` to show the process log. The auto-refresh
and all-namespaces toggles remain on `C-c C-r` and `C-c C-a`.

## Editing a resource

After describing a resource in YAML format, you can edit the buffer and hit `C-c C-c` to apply your changes.

For example, if you want to edit a deployment, you can switch the resource with `R` and select "Deployments", then press return with the cursor on the row you wish to edit, edit the buffer, and hit `C-c C-c` to apply.

Alternatively, you can hit `E` to then select the resource type and the resource name of what you want to edit.

The `j` action uses `kubectl rollout restart deployment/NAME` to restart the
selected deployments. The previous `kubel-jab-deployment` function remains an
alias for `kubel-restart-deployment`. There is no need to inject a dummy environment
variable or label to initiate a restart. Completion of the command means the
restart was requested; use automatic refresh to follow pod progress.

## Port forwarding

In the services view, `p` forwards the service at point (for example,
`service/my-proxy` with ports `8080:80`). In the pods view it forwards the pod
at point; other resource views prompt for a pod. The selected row's namespace
is used, including in the all-namespaces view. Service remote ports can be
numbers or names, such as `8080:http`.

## Customize

- By default, kubel log tails from the last 100 lines, you can change the `kubel-log-tail-n` variable to set another line number.
- If you need to switch or set your kubectl config file by setting your `KUBECONFIG` environment variable, you can use the wrapper function `kubel-set-kubectl-config-file` or the `K` shortcut.
- `kubel-resource-cache-ttl` defaults to 300 seconds for API resource types; `nil`
  disables expiry and `0` revalidates on every invocation.
- `kubel-resource-cache-retry-delay` defaults to 30 seconds after discovery failures.
- `kubel-resource-request-timeout` defaults to `"30s"` for API resource discovery.
- `kubel-namespace-cache-ttl` defaults to 300 seconds. Set it to `nil` to keep cached
  results until explicitly refreshed, or `0` to revalidate on each invocation.
- `kubel-namespace-request-timeout` defaults to `"30s"` for namespace discovery requests.
- `kubel-namespace-cache-retry-delay` defaults to 30 seconds after a failed request;
  the prefix argument bypasses that delay. Failures retain the last successful list.
- Namespace listing for auto-completion is controlled by `kubel-use-namespace-list`:
  - auto - default, check permissions asynchronously and cache both allowed and denied results
  - on - fetch namespace lists asynchronously without a separate permission check
  - off - use namespace history and defaults without issuing namespace requests

## Releases

See the [CHANGELOG.md](CHANGELOG.md) for the list of changes and maybe upcoming features.
