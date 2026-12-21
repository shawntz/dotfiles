<p align="center">
  <img src=".github/media/icon-256.png" width="128" alt="The app icon, a purple pixel-art screen with a shell prompt and a yellow star">
</p>

<h1 align="center">Shawn's Dotfiles</h1>

<p align="center">one Mac, zero lumps</p>

<p align="center">A Mac app and a command line tool that set up a new Mac from a folder of YAML files. Fork it and change the YAML to set up yours.</p>

<p align="center">
  <a href="https://github.com/shawntz/dotfiles/actions/workflows/installer.yml"><img src="https://github.com/shawntz/dotfiles/actions/workflows/installer.yml/badge.svg?branch=master" alt="Status of the installer CI workflow on master"></a>
  <img src="https://img.shields.io/badge/runs%20on-macOS%2027%2B-8a5cd0" alt="Runs on macOS 27 or later">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-ff6fb5" alt="MIT license"></a>
</p>

![A whole run of the installer, from the welcome screen and its plan of 17 steps, through the question for your Git name, the admin password, the log of every command and the GitHub sign-in code, to the finished screen and its checklist](.github/media/tour.gif)

Lumpy Space Princess (LSP) from Adventure Time narrates. Each step puts one of eight [fan-made](#fan-art) pixel-art characters on screen, and that character says its own lines while its step runs. The GIF uses sample data.

## What it does

Open the app on a new Mac and press START. It installs Apple's Command Line Tools and Homebrew first. Xcode is huge, so it downloads in the background while my apps, Homebrew packages and AI tools install.

The app makes an SSH key, signs in to GitHub and turns on commit signing. It writes my shell, editor, terminal and keyboard config and sets macOS preferences. You end on a checklist of what only you can do, such as logging out so the new key repeat takes effect.

Most items check what is already there, so a second run only does what is missing. In a terminal, `shawn install` runs the same steps from the same YAML.

## Try it

It runs on macOS 27 or later, which means an Apple silicon Mac.

Download the disk image from the [releases page](https://github.com/shawntz/dotfiles/releases), open it and drag Dotfiles onto Applications. If macOS refuses to open the app, click Open Anyway in System Settings, under Privacy & Security.

The app changes nothing until you press START. Turn on DRY RUN first to see what each item would do.

With Xcode 27 or later, you can build it from a checkout instead:

```sh
git clone --depth=1 https://github.com/shawntz/dotfiles.git
cd dotfiles/installer && make run
```

`make run` builds the app and opens it in demo mode, a dry run that treats your Mac as new and starts by itself.

## Run it for real

A real run makes your Mac match this config. You get my apps, key remaps, shell and macOS settings, and a Dock that keeps only six apps and your `~/Developer` folder. There is no uninstall. Files it replaces go to `~/.shawn/backups/<run>/`. Fork it and [change the config](#make-it-yours) before you run it on a Mac you care about.

## When it needs you

![The six screens where the app asks or tells you something: the customize screen, the question for your Git name, the admin password, the App Store sign-in, the GitHub code and a finished dry run with its log](.github/media/sheets.gif)

The config ships no name or email. The app asks for yours once and keeps the answers in `~/.shawn/answers.json`. It asks for your admin password once per run. A script can't sign in to the App Store, so the app asks you to sign in yourself or skip the App Store apps. For GitHub, it shows a one-time code and opens the page where you paste it.

> "Your name, not mine. Putting mine on your commits would be so awkward."\
> LSP, when the installer asks a question

## The config

Everything the installer does lives in [`installer/config`](installer/config). A step is one file in `steps/` with a title and a list of items. Here is `steps/13-webapps.yaml` without its comments:

```yaml
id: webapps
title: Web Apps
subtitle: Websites as standalone apps
mascot: bubblegum

items:
  - webapp: Carbon
    url: https://my.carbonapp.co
  - webapp: X
    url: https://x.com
```

A `webapp:` item builds an app in `/Applications` with its own window, Dock icon and sign-in. `mascot: bubblegum` puts Princess Bubblegum on screen for that step, and she says her lines from [`fun/voices/bubblegum.yaml`](installer/config/fun/voices/bubblegum.yaml).

An item starts with its kind and the thing it acts on. These lines come from other steps, and the comments are mine:

```yaml
- brew: ripgrep
- cask: slack
  app: Slack.app                # a Slack.app already in /Applications counts as installed
- mas: 937984704                # the App Store id
  name: Amphetamine
- ssh-key: ~/.ssh/id_ed25519    # never overwrites a key
- manual: Log out and back in   # a line on the checklist at the end
```

This config has 184 items in 17 steps. The CUSTOMIZE… screen has a checkbox for each step and item. They all start checked except exo, which only clusters of Macs need. The manual lists all [29 item kinds](installer/README.md#item-kinds).

## Make it yours

Fork the repo. You never edit Swift.

1. Clone your fork to `~/Developer/dotfiles`. That is where `shawn` looks for the repo.
2. In `installer/config/installer.yaml`, point `remote.repo` and `vars.dotfiles_repo` at your fork and set `vars.github_user` to your GitHub username. Change `name:` and `tagline:` while you're there. The banner in the window is the ASCII art in `fun/header.txt`.
3. Delete what you don't want from `steps/`, and put your own dotfiles in `files/`.
4. If the Mac you use now runs macOS 27 or later and has Xcode 27 or later, copy its packages into the config. Run `swift build` in `installer/`, then `.build/debug/shawn drift --write --repo ~/Developer/dotfiles`. That adds a line to the step files for each Homebrew, App Store and npm package the config lacks.
5. In `installer/`, run `make validate` to check the config, then `make run` to watch it in a dry run.
6. Push to `master` on your fork. The app you build in the next step fetches its config from there when it starts. The one on my releases page fetches mine.
7. Run `make app SIGN_IDENTITY=-` in `installer/`. It builds `build/Dotfiles.app`, signed ad hoc. Copy it to the new Mac and open it. If macOS refuses, use Open Anyway as in [Try it](#try-it).

> "This list is long. Good thing I can stretch all the way to the bottom."\
> Jake, during the packages step

Some names live in the Swift code and stay mine after a fork: the `shawn` command, the `~/.shawn` and `~/.config/shawn` folders, the `~/Library/Logs/ShawnsDotfiles` log folder and the `com.shawnschwartz` bundle ids.

## The `shawn` command

The installer puts `shawn` in `~/.local/bin`. `shawn` has 37 commands, and [`cli.yaml`](installer/config/cli.yaml) defines 14 of them. Adding one takes a few lines of YAML and no rebuild. This one is a made-up example:

```yaml
commands:
  hello:
    section: Fun
    summary: Say hello
    run: echo "hello, $1"
```

`shawn` can also edit the config:

```sh
shawn add cask figma --pr
```

That installs Figma, adds its line to `steps/04-apps.yaml`, commits it on a branch, pushes and opens a pull request. After the merge, every Mac with `shawn` pulls the change on its next command, and `shawn install` installs it there. A new Mac fetches it when the app starts.

`shawn remove cask figma --pr` does the reverse. It uninstalls Figma with Homebrew and opens a pull request that deletes the line.

`shawn help` lists every command. The [manual](installer/README.md) covers every built-in command and flag, how `shawn` updates itself, and how to build, sign and release the app.

## Local models

`shawn llm` downloads open models, serves them on this Mac, says which ones fit in its memory, and points OpenCode and Pi at them. The models are listed in [`llm/models.yaml`](installer/config/llm/models.yaml), and nothing is downloaded until you ask. On a new Mac, once the installer has finished:

```sh
shawn llm setup                    # checks the Mac, then asks before installing mlx-lm, LM Studio, OpenCode or Pi
shawn llm list                     # each model's size, whether it is downloaded, and whether it fits
shawn llm pull qwen3.6-35b-a3b     # 38 GB from Hugging Face
shawn llm serve qwen3.6-35b-a3b    # starts mlx_lm.server on port 8080 and waits for a reply
shawn llm use qwen3.6-35b-a3b      # makes it OpenCode's and Pi's default model, as local/qwen3.6-35b-a3b
shawn llm bench                    # time to first token, prefill and decode speed, kept in ~/.shawn/llm/bench.jsonl
shawn llm chat                     # a chat page in the browser that loads nothing from the internet
shawn llm status                   # what is running, on which port, with how much memory
shawn llm stop
```

The registry is sized for a Mac Studio with an M2 Ultra and 64 GB, of which macOS lets the GPU use 48 GB. The five models tagged `studio` are 20 to 38 GB each and fit there with a full context: qwen3.6-35b-a3b, qwen3.8-27b, glm-4.7-flash, kat-coder and muse-30b. `shawn llm list` shows every model in the registry with its size, whether it is downloaded and whether it fits, and `shawn llm pull <alias>` downloads one. On a Mac with less memory, start with deepseek-qwen-4b, which is 3 GB.

Pi comes from [its own installer](https://docs.pi.dev/latest/quickstart), as Claude Code and Grok do, and `shawn upgrade` runs `pi update`.

`serve` gives a model the context length from the registry, 131,072 tokens by default, and lowers it when the model was made for less or the memory cannot hold it. It refuses to load a model that another backend already has in memory, because two copies take twice the memory.

`use` adds the model to `~/.config/opencode/opencode.jsonc` and Pi's `~/.pi/agent/models.json` and `settings.json`, under the provider `local`, and changes nothing else in them, comments included. It backs each file up to `~/.shawn/backups` first. `shawn llm use <alias> --dry-run` prints the changes as a diff.

With [Tailscale](https://tailscale.com) on both Macs, a MacBook can use a model the Studio serves. On a Mac where Tailscale is connected, `serve` also shares the model on the tailnet at `http://<the Mac's tailnet name>/llm/<alias>/v1`. `use` on the MacBook finds it there when the MacBook does not run the model itself, and writes the Studio's address into OpenCode and Pi. `stop` stops sharing it, `status` lists what each Mac on the tailnet shares, and `serve --local` keeps a model to its own Mac. The model's server has no password, so any device your tailnet's access rules let reach the Studio can use it.

A model too large for one Mac can run on several with exo. `shawn llm cluster init` checks the Mac, opens exo and prints what each Mac needs, including how to turn on RDMA over Thunderbolt 5, which is done in Recovery and which `shawn` leaves to you. `shawn llm cluster status` lists the Macs that joined and what keeps them off RDMA, and `shawn llm cluster serve <alias>` loads a model across them. On one Mac, a model that fits runs faster without exo.

The installer app can download models too. Its LOCAL MODELS… screen lists what Hugging Face's mlx-community has, with each model's size and whether it fits this Mac. The registry's models come first when they fit. None is checked to begin with, and the checked ones download at the end of the run. `shawn llm pull mlx-community/<name>` downloads one that is not in the registry. A model added either way goes in `~/.config/shawn/llm.yaml`, which stays on that Mac, and so does a change for one Mac, such as a shorter context on a Mac mini. The [manual](installer/README.md#local-models) has the details.

## Fan art

Lumpy Space Princess, Finn, Jake, BMO, Princess Bubblegum, Marceline, the Ice King and Gunter appear here as fan art. Each one is original pixel art in the style of Adventure Time. Adventure Time and its characters are © Cartoon Network. This project is fan-made and not affiliated with Cartoon Network. The characters' lines on this page are original lines in their voices, not quotes from the show.

## License

MIT. See [LICENSE](LICENSE).
