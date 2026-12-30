#!/bin/bash
# =============================================================================
#  ListingVideos-LS — "Custom Server" provisioning
#
#  Intended path in the templates repo:
#      Square-Yards/ComfyUI_Docker/vast-template/ListingVideosCustomServer.sh
#
#  What it builds, from a fresh rent to a runnable pipeline:
#    ComfyUI (image's, 18188) + 2 worker instances (5000, 5001), 8 pinned node
#    packs, 10 weights (~93 GiB) + RMBG-2.0, the pipeline venv, VibeVoiceTTS
#    (weights + .deps overlay + supervisor service) and the .env the code reads.
#
#  ---------------------------------------------------------------------------
#  REQUIRED at rent time (Docker options / --env on the template):
#    GIT_READ_TOKEN   PAT with Contents:read on BOTH private repos
#                     (Square-Yards/ListingVideos-LS and Square-Yards/VibeVoiceTTS).
#                     The instance's own GITHUB_API_TOKEN cannot see either repo.
#    HF_TOKEN          Hugging Face token for the model downloads. The image
#                     already exports this name, so setting it in the template
#                     replaces whatever the box came with. Needed for the gated
#                     LTX-2.5 set; every other weight here is public.
#  OPTIONAL:
#    KEY_GATEWAY_SECRET  64 hex, same value as the PC's gateway .env. Without it
#                        the .env gets a placeholder and Gemini/GCS calls fail.
#    MONGODB_URI         the UAT job poller's Mongo connection string. The
#                        reference box keeps it in .env, so a provisioned box
#                        needs it too or job_poller.py fetches nothing.
#    PIPELINE_BRANCH     default Custom_Server
#    COMFY_WORKERS       default 2 = three ComfyUI instances, one per
#                        COMFY_ENDPOINT_* (18188 / 5000 / 5001). The endpoints
#                        are role-based, not a pool (comfy_api.py: portrait->1,
#                        animate->2, lipsync->3) and the stages run strictly
#                        sequentially, so the point of three instances is that
#                        each stage keeps its own models warm instead of
#                        reloading a 22 B transformer per image. Peak VRAM stays
#                        at one LTX load because both LTX graphs end in a
#                        VRAMCleanup node. 0 collapses all three onto 18188.
#    COMFYUI_PIN         default empty = leave the image's commit alone.
#                        The reference box is v0.46.0-58-g7c78b5641, i.e. 58
#                        commits PAST the v0.46.0 tag — checking out the tag
#                        would move you backwards off a verified state.
#    LTX25_REPO          source for the Lipsync set, default Lightricks/LTX-2.5
#                        (gated — see KNOWN GAPS below).
#  ---------------------------------------------------------------------------
#  KNOWN GAPS — deliberate TODOs, not oversights:
#   1. LTX-2.5 (Lipsync, 36.1 GiB) returns 403 for the account this instance's
#      HF_TOKEN belongs to (krishnat-sy has not accepted the license). Until
#      that is resolved, mirror the 4 files to e.g. squareyards/LTX-2.5 and
#      pass LTX25_REPO=squareyards/LTX-2.5. Lipsync is the only stage affected.
#   2. params.json — a template cannot inject a file at boot. Needs a private
#      HF repo or a URL; see provisioning_params_json.
#   3. Two PC-side reverse tunnels are outside this script's reach: the key
#      gateway on 18787 and the videos-manager on 18013. No provisioning script
#      can open them — see SERVER_SETUP.md §6 for the PC-side `ssh -R`.
#   4. VibeVoiceTTS is verified working on the reference box (2026-11-27: a real
#      POST /generate returned 200 with 140 KB of audio). Its block mirrors the
#      live service exactly — pipeline venv + a .deps PYTHONPATH overlay, run
#      with `uvicorn app:app`, which is why app.py is NOT patched here. It needs
#      the pipeline venv, so it runs after that group, not in parallel with it.
#      The model repo (squareyards/VibeVoice-7B-Custom) is public; the code repo
#      is private, so it still needs GIT_READ_TOKEN.
# =============================================================================

set -eo pipefail

WORKSPACE=${WORKSPACE:-/workspace}
COMFYUI_DIR=${WORKSPACE}/ComfyUI
PIPELINE_DIR=${WORKSPACE}/ListingVideos-LS
VIBETTS_DIR=${WORKSPACE}/VibeVoiceTTS
LOG_DIR=/var/log/portal
STATUS_FILE=/tmp/provisioning-status
ISSUES_FILE=${WORKSPACE}/PROVISIONING_ISSUES.txt

PIPELINE_BRANCH=${PIPELINE_BRANCH:-Custom_Server}
VIBETTS_BRANCH=${VIBETTS_BRANCH:-master}
COMFYUI_PIN=${COMFYUI_PIN:-}
LTX25_REPO=${LTX25_REPO:-Lightricks/LTX-2.5}
VIBETTS_MODEL_REPO=${VIBETTS_MODEL_REPO:-squareyards/VibeVoice-7B-Custom}
MIN_FREE_GIB=${MIN_FREE_GIB:-130}
# 2 = three ComfyUI instances, one per COMFY_ENDPOINT_* (18188 / 5000 / 5001).
# 0 = a single instance on 18188 behind all three endpoint vars, which is what
# the reference box happens to run today.
COMFY_WORKERS=${COMFY_WORKERS:-2}

# -----------------------------------------------------------------------------
# Model manifest — "folder|url", every path verified against the source repo's
# file listing on 2026-11-27. ComfyUI 0.46 joins model paths exactly (no
# recursive basename search), so the folder here is the folder it must land in.
# -----------------------------------------------------------------------------
DIFFUSION_MODELS=(
  "diffusion_models|https://huggingface.co/black-forest-labs/FLUX.2-klein-9b-kv-fp8/resolve/main/flux-2-klein-9b-kv-fp8.safetensors"
  "diffusion_models|https://huggingface.co/black-forest-labs/FLUX.2-klein-4b-fp8/resolve/main/flux-2-klein-4b-fp8.safetensors"
  "diffusion_models|https://huggingface.co/${LTX25_REPO}/resolve/main/diffusion_models/ltx-2.5-22b-distilled-transformer-comfy-int8-convrot.safetensors"
)
TEXT_ENCODERS=(
  "text_encoders|https://huggingface.co/fangg2000/qwen_3_8b_fp8mixed/resolve/main/qwen_3_8b_fp8mixed.safetensors"
  "text_encoders|https://huggingface.co/Comfy-Org/flux-2-klein/resolve/main/split_files/text_encoders/qwen_3_4b.safetensors"
  "text_encoders|https://huggingface.co/${LTX25_REPO}/resolve/main/text_encoders/gemma4-12b-with-proj-ltx-2.5-comfy-int8-convrot.safetensors"
)
VAE_MODELS=(
  "vae|https://huggingface.co/Comfy-Org/flux-2-klein/resolve/main/split_files/vae/flux2-vae.safetensors"
  "vae|https://huggingface.co/${LTX25_REPO}/resolve/main/vae/ltx-2.5-video-vae-bf16.safetensors"
  "vae|https://huggingface.co/${LTX25_REPO}/resolve/main/vae/ltx-2.5-audio-vae-bf16.safetensors"
)
LORA_MODELS=(
  "loras|https://huggingface.co/Lightricks/LTX-2-19b-LoRA-Camera-Control-Dolly-In/resolve/main/ltx-2-19b-lora-camera-control-dolly-in.safetensors"
)

# Pinned to the commits that were live and proven together on the reference box.
NODES=(
  "kijai/ComfyUI-KJNodes|ComfyUI-KJNodes|1762f9a"
  "Kosinkadink/ComfyUI-VideoHelperSuite|ComfyUI-VideoHelperSuite|775ae69"
  "1038lab/ComfyUI-RMBG|ComfyUI-RMBG|f871167"
  "Lightricks/ComfyUI-LTXVideo|ComfyUI-LTXVideo|ced6bad"
  "LAOGOU-666/Comfyui-Memory_Cleanup|Comfyui-Memory_Cleanup|58de13a"
  "Aryan185/ComfyUI-ExternalAPI-Helpers|ComfyUI-ExternalAPI-Helpers|0efcb5e"
  "Comfy-Org/ComfyUI-Manager|ComfyUI-Manager|8ff2ba8f"
  "SethRobinson/comfyui-workflow-to-api-converter-endpoint|comfyui-workflow-to-api-converter-endpoint|bc85382"
)

APT_PACKAGES=("ffmpeg" "libgl1" "fonts-dejavu-core")

# =============================================================================
# Helpers
# =============================================================================
log() { echo "[custom-server] $*"; }

# Runs a group in isolation: a failure is recorded, never fatal to the rest.
# With `&` + `wait` under `set -e`, one bad URL would otherwise abort all of
# provisioning — and because both Comfy services wait on /.provisioning_complete,
# that presents as "ComfyUI won't start" rather than "URL 4 of 19 404'd".
group() {
  local name="$1"; shift
  ( set +e; "$@" ) > "${LOG_DIR}/provisioning-${name}.log" 2>&1
  local rc=$?
  echo "${rc} ${name}" >> "${STATUS_FILE}"
  [ $rc -eq 0 ] && log "${name}: ok" || log "${name}: FAILED rc=${rc} (see ${LOG_DIR}/provisioning-${name}.log)"
}

# Validated single-file download.
#   dl <url> <dest> [min_bytes]
# `curl -f` is the whole point: without it a 403 body is written to disk as
# foo.safetensors, and an exists-skip guard then keeps that poison forever.
dl() {
  local url="$1" dest="$2" min_bytes="${3:-1048576}"
  if [ -f "$dest" ] && _size_ok "$dest" "$min_bytes"; then
    log "exists, skipping: $(basename "$dest")"
    return 0
  fi
  local auth=()
  case "$url" in
    *huggingface.co*) if [ -n "${HF_TOKEN}" ]; then auth=(-H "Authorization: Bearer ${HF_TOKEN}"); fi ;;
    *civitai.com*)    if [ -n "${CIVITAI_TOKEN}" ]; then auth=(-H "Authorization: Bearer ${CIVITAI_TOKEN}"); fi ;;
  esac
  mkdir -p "$(dirname "$dest")"
  log "downloading $(basename "$dest")"
  curl -fL --retry 3 --retry-delay 5 --continue-at - --max-time 7200 \
       "${auth[@]}" -o "$dest" "$url" || { rm -f "$dest"; log "FAILED $url"; return 1; }
  case "$dest" in
    *.safetensors) _is_safetensors "$dest" || { rm -f "$dest"; log "CORRUPT (not a safetensors container): $dest"; return 1; } ;;
  esac
  _size_ok "$dest" "$min_bytes" || { rm -f "$dest"; log "TOO SMALL (<${min_bytes}B): $dest"; return 1; }
}

_size_ok() { [ -f "$1" ] && [ "$(stat -c%s "$1")" -ge "$2" ]; }

_is_safetensors() {
  python3 - "$1" <<'PY'
import sys, struct
try:
    with open(sys.argv[1], "rb") as f:
        n = struct.unpack("<Q", f.read(8))[0]
        if n == 0 or n > 2**26:
            sys.exit(1)
        sys.exit(0 if f.read(1) == b"{" else 1)
except Exception:
    sys.exit(1)
PY
}

# Multi-file repos must use the HF client: a flat curl cannot reproduce a
# directory (RMBG-2.0 needs model.safetensors + config.json + birefnet.py +
# BiRefNet_config.py side by side, or the node's AutoModel fails to load).
dl_repo_dir() {
  local repo="$1" dest="$2" include="${3:-}"
  if [ -d "$dest" ] && [ -n "$(ls -A "$dest" 2>/dev/null)" ]; then
    log "exists, skipping repo: $dest"
    return 0
  fi
  mkdir -p "$dest"
  local cli=hf
  command -v hf >/dev/null 2>&1 || cli=huggingface-cli
  if [ -n "$include" ]; then
    HF_TOKEN="${HF_TOKEN}" "$cli" download "$repo" --local-dir "$dest" --include "$include"
  else
    HF_TOKEN="${HF_TOKEN}" "$cli" download "$repo" --local-dir "$dest"
  fi
}

# Clones a private repo without ever writing the token into .git/config or argv.
git_clone() {
  local repo="$1" dest="$2" branch="$3"
  local cred=/tmp/.gh-creds.$$
  printf 'https://x-access-token:%s@github.com\n' "${GIT_READ_TOKEN}" > "$cred"
  chmod 600 "$cred"
  GIT_TERMINAL_PROMPT=0 git -c "credential.helper=store --file=$cred" \
      clone -q --branch "$branch" "https://github.com/${repo}.git" "$dest"
  local rc=$?
  rm -f "$cred"
  [ $rc -eq 0 ] || { log "CLONE FAILED ${repo} (branch ${branch}) — is GIT_READ_TOKEN valid and entitled?"; return 1; }
  git -C "$dest" remote set-url origin "https://github.com/${repo}.git"
  log "cloned ${repo}@${branch} -> ${dest}"
}

# =============================================================================
# Groups
# =============================================================================
provisioning_check_disk() {
  local free
  free=$(df -BG --output=avail / | tail -1 | tr -dc '0-9')
  log "free space on / : ${free} G (need >= ${MIN_FREE_GIB} G for 105 GiB of weights + render output)"
  if [ "${free}" -lt "${MIN_FREE_GIB}" ]; then
    echo "Disk: only ${free} G free; the model set is 105 GiB and one listing writes several GB of intermediates. Rent >= 200 G." >> "${ISSUES_FILE}"
    log "WARNING: below ${MIN_FREE_GIB} G — downloads may run out of space mid-file"
  fi
}

provisioning_apt() {
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${APT_PACKAGES[@]}"
}

provisioning_comfyui() {
  if [ -n "${COMFYUI_PIN}" ]; then
    git -C "${COMFYUI_DIR}" fetch --all --tags -q
    git -C "${COMFYUI_DIR}" checkout -q "${COMFYUI_PIN}"
  else
    log "ComfyUI left at the image's commit: $(git -C "${COMFYUI_DIR}" describe --tags --always)"
  fi
}

provisioning_models() {
  local entry folder url
  for entry in "${DIFFUSION_MODELS[@]}" "${TEXT_ENCODERS[@]}" "${VAE_MODELS[@]}" "${LORA_MODELS[@]}"; do
    folder="${entry%%|*}"; url="${entry#*|}"
    dl "$url" "${COMFYUI_DIR}/models/${folder}/$(basename "$url")" 10485760 || log "continuing past $(basename "$url")"
  done
  # RMBG-2.0: 4-file directory. B1X5/RMBG-2.0 is gated (401); 1038lab's mirror
  # is public and carries the identical four files.
  dl_repo_dir "1038lab/RMBG-2.0" "${COMFYUI_DIR}/models/RMBG/RMBG-2.0"
}

provisioning_nodes() {
  local entry slug dir pin
  cat > /tmp/pin.txt <<'EOF'
torch==2.10.0+cu130
torchvision==0.25.0+cu130
numpy==1.26.4
EOF
  cd "${COMFYUI_DIR}/custom_nodes"
  for entry in "${NODES[@]}"; do
    IFS='|' read -r slug dir pin <<< "$entry"
    if [ ! -d "$dir" ]; then
      git clone -q "https://github.com/${slug}.git" "$dir"
    fi
    git -C "$dir" fetch -q --all --tags || true
    git -C "$dir" checkout -q "$pin"
    if [ -f "$dir/requirements.txt" ]; then
      # Constraint file + headless OpenCV: a pack's loose requirements.txt must
      # not churn a working Blackwell torch, and opencv-python and the headless
      # build write the same cv2/ tree and corrupt each other.
      grep -viE '^opencv-python$' "$dir/requirements.txt" > /tmp/nreq.txt || true
      uv pip install --python /venv/main/bin/python -c /tmp/pin.txt -r /tmp/nreq.txt || \
        log "node deps failed for $dir (RMBG's are optional — only its SAM nodes need them)"
    fi
  done
}

provisioning_pipeline_repo() {
  [ -n "${GIT_READ_TOKEN}" ] || { echo "GIT_READ_TOKEN unset — cannot clone the private pipeline repo." >> "${ISSUES_FILE}"; return 1; }
  git_clone "Square-Yards/ListingVideos-LS" "${PIPELINE_DIR}" "${PIPELINE_BRANCH}" || return 1

  cd "${PIPELINE_DIR}"
  # Before the installs, so a failed package still leaves a usable .env behind.
  provisioning_env_file
  provisioning_params_json
  # --system-site-packages is what keeps this off the disk: the requirements
  # file carries --pre + the nightly cu128 index, so a plain venv resolves a
  # second ~12 GB torch. Strip torch and the two index option lines.
  uv venv --python /venv/main/bin/python --system-site-packages .venv
  grep -vE '^(torch|torchvision|--pre|--extra-index-url)' requirements.txt > /tmp/reqs-notorch.txt
  # setuptools<81: librosa 0.10.1 imports pkg_resources, which newer setuptools (the image has 82)
  # no longer ships. pymongo: job_poller.py.
  VIRTUAL_ENV="${PIPELINE_DIR}/.venv" uv pip install -r /tmp/reqs-notorch.txt "setuptools<81" pymongo \
    --index-strategy unsafe-best-match || \
    { echo "Pipeline packages failed to install — main.py will not run. See ${LOG_DIR}/provisioning-pipeline.log." >> "${ISSUES_FILE}"; return 1; }

  provisioning_job_poller_service

  # What main.py and job_poller.py import, so a broken package shows up here and not on the first job.
  .venv/bin/python -c "import librosa, librosa.util, moviepy.editor, decord, cv2, websocket, pymongo, google.genai, google.cloud.storage" || \
    { echo "The pipeline venv cannot import its packages — main.py will not run. See ${LOG_DIR}/provisioning-pipeline.log." >> "${ISSUES_FILE}"; return 1; }
  .venv/bin/python -c "import torch; assert torch.cuda.is_available(), 'venv lost /venv/main torch — rebuilt without --system-site-packages'; print('pipeline torch', torch.__version__)" || \
    { echo "The pipeline venv has no working CUDA torch. See ${LOG_DIR}/provisioning-pipeline.log." >> "${ISSUES_FILE}"; return 1; }
}

provisioning_job_poller_service() {
  # Never autostarts: it needs the PC side (gateway + tunnels) up first.
  mkdir -p "${PIPELINE_DIR}/logs"
  cat > /etc/supervisor/conf.d/job_poller.conf <<EOF
[program:job_poller]
; Claims jobs from MongoDB and renders them with main.py. Start by hand once the PC side is up:
; supervisorctl start job_poller
; Must use the pipeline .venv; /venv/main cannot run the pipeline.
command=${PIPELINE_DIR}/.venv/bin/python ${PIPELINE_DIR}/job_poller.py
directory=${PIPELINE_DIR}
environment=PYTHONUNBUFFERED="1",PATH="${PIPELINE_DIR}/.venv/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
autostart=false
autorestart=true
; stop main.py with it; an interrupted job returns to PENDING when its lease expires
stopasgroup=true
killasgroup=true
stopwaitsecs=60
redirect_stderr=true
stdout_logfile=${PIPELINE_DIR}/logs/job_poller.log
stdout_logfile_maxbytes=10MB
stdout_logfile_backups=1
EOF
  supervisorctl reread && supervisorctl update
}

provisioning_env_file() {
  # Bare host:port — comfy_api.py builds http://{endpoint} and ws://{endpoint}/ws.
  # 18188, not 8188: 8188 is only the portal's external_port label; ComfyUI
  # binds 18188 (COMFYUI_ARGS). Pointing endpoint 1 at 8188 fails on connect.
  # Three endpoints, three instances: endpoint N gets its own ComfyUI so the
  # pipeline's three workflow slots can run without queueing behind one another.
  # COMFY_WORKERS=0 collapses 2/3 back onto 18188 — the reference box currently
  # runs that way (its .env: "One ComfyUI serves all three workflows"), which is
  # safe when LTX stages are kept serial, since two 22B loads will not fit in
  # 32 GB at once.
  local e2=127.0.0.1:18188 e3=127.0.0.1:18188
  if [ "${COMFY_WORKERS}" = "2" ]; then e2=127.0.0.1:5000; e3=127.0.0.1:5001; fi
  # Private from the start; umask is put back so later installs stay readable.
  local old_umask; old_umask=$(umask); umask 077
  cat > "${PIPELINE_DIR}/.env" <<EOF
# Server env. No Google credentials here: all Google calls go through the key gateway on the PC.
KEY_GATEWAY_URL=http://127.0.0.1:18787
# KEY_GATEWAY_SECRET is the PC gateway's own value; never commit it.
KEY_GATEWAY_SECRET=${KEY_GATEWAY_SECRET:-REPLACE_WITH_64_HEX_FROM_THE_PC_GATEWAY_ENV}

# UAT job poller (job_poller.py). VIDEOS_MANAGER_URL is a fourth PC-side
# reverse tunnel, like the gateway on 18787.
MONGODB_NAME=${MONGODB_NAME:-sqy-videos-manager-uat}
JOB_SOURCE=${JOB_SOURCE:-mongo}
POLL_VIDEO_TYPES=${POLL_VIDEO_TYPES:-DSEVIDEOS}
LEASE_MINUTES=${LEASE_MINUTES:-120}
VIDEOS_MANAGER_URL=http://127.0.0.1:18013
MONGODB_URI=${MONGODB_URI:-}

# Render services (internal only). One ComfyUI serves all three workflows;
# VibeVoice is supervisor "vibevoice".
COMFY_ENDPOINT_1=127.0.0.1:18188
COMFY_ENDPOINT_2=${e2}
COMFY_ENDPOINT_3=${e3}
VIBETTS_ENDPOINT=127.0.0.1:8000
EOF
  chmod 600 "${PIPELINE_DIR}/.env"
  umask "${old_umask}"
  [ -n "${KEY_GATEWAY_SECRET}" ] || echo "KEY_GATEWAY_SECRET was not set — .env holds a placeholder, so every Gemini/GCS call will fail until it is filled in." >> "${ISSUES_FILE}"
  [ -n "${MONGODB_URI}" ] || [ "${JOB_SOURCE}" != "mongo" ] || echo "MONGODB_URI was not set — job_poller.py with JOB_SOURCE=mongo cannot fetch jobs. Pass it at rent time or set JOB_SOURCE=api." >> "${ISSUES_FILE}"
  # The retired GOOGLE_* keys must not come back: the server holds no Google
  # credential by design (SERVER_SETUP.md §6).
  grep -qE 'GOOGLE_API_KEY|GOOGLE_APPLICATION_CREDENTIALS' "${PIPELINE_DIR}/.env" && \
    { echo ".env contains a Google credential — the key gateway design is broken"; return 1; } || true
}

provisioning_params_json() {
  # TODO(user): a Vast template cannot place a file on disk at boot — only env
  # vars and URLs reach a fresh box. Point this at a private HF repo (or any
  # URL) that holds params.json, then drop the TODO.
  if [ -n "${PARAMS_JSON_URL}" ]; then
    dl "${PARAMS_JSON_URL}" "${PIPELINE_DIR}/params.json" 2 || return 1
    log "params.json fetched"
  else
    echo "params.json: PARAMS_JSON_URL unset, so the repo has no params.json. Set PARAMS_JSON_URL to a private location holding it." >> "${ISSUES_FILE}"
    log "TODO: params.json not placed"
  fi
}

provisioning_vibetts() {
  [ -n "${GIT_READ_TOKEN}" ] || { echo "GIT_READ_TOKEN unset — VibeVoiceTTS not installed (custom voices will fail)." >> "${ISSUES_FILE}"; return 1; }
  [ -x "${PIPELINE_DIR}/.venv/bin/python" ] || { echo "VibeVoiceTTS skipped: the pipeline venv is missing, and VibeVoice runs on it." >> "${ISSUES_FILE}"; return 1; }
  git_clone "Square-Yards/VibeVoiceTTS" "${VIBETTS_DIR}" "${VIBETTS_BRANCH}" || return 1

  # app.py hardcodes model_path = "VibeVoice-7B" relative to CWD, so the HF
  # repo (named ...-7B-Custom) must land in a directory called VibeVoice-7B.
  # Use the HF client, not a git-lfs clone: an lfs clone keeps a second copy of
  # every shard under .git/lfs — the reference box spent 35 G on a 17.4 GiB repo.
  dl_repo_dir "${VIBETTS_MODEL_REPO}" "${VIBETTS_DIR}/VibeVoice-7B" || \
    { echo "VibeVoice model download failed (custom voices will fail)." >> "${ISSUES_FILE}"; return 1; }

  # NOT a second venv, deliberately. requirements.txt pins transformers==4.51.3
  # while the pipeline pins 4.48.0, so the VibeVoice-only packages go into a
  # --target overlay that the service puts on PYTHONPATH, and torch stays the
  # pipeline venv's cu130 build. Installing torch here would burn ~12 G and the
  # pinned nightly cu128 index has no sm_120 kernels, so it would also break
  # Blackwell. fastapi/uvicorn are absent from the pipeline venv, so this
  # overlay is load-bearing, not an optimisation.
  # Exactly the reference box's overlay, with --no-deps. Resolving requirements.txt into --target
  # ignores what the venv already has: it pulls a second torch (2.16 + its CUDA stack) that would
  # shadow the working cu130 build, and diffusers 0.39, which breaks on huggingface_hub 0.36.
  # Everything else VibeVoice imports (torch, librosa, numpy, ...) comes from the pipeline venv.
  uv pip install --python "${PIPELINE_DIR}/.venv/bin/python" --no-deps \
    --target "${VIBETTS_DIR}/.deps" \
    transformers==4.51.3 accelerate==1.6.0 diffusers==0.33.1 peft==0.22.0 \
    fastapi==0.165.0 starlette==1.10.0 uvicorn==0.54.0 anyio==4.16.0 sniffio==1.3.1 \
    h11==0.16.0 click==8.5.1 annotated-types==0.8.0 typing-inspection==0.4.5 || \
    { echo "VibeVoice packages failed to install (custom voices will fail)." >> "${ISSUES_FILE}"; return 1; }
  PYTHONPATH="${VIBETTS_DIR}/.deps" "${PIPELINE_DIR}/.venv/bin/python" -c "import transformers, diffusers, accelerate, peft, fastapi, uvicorn, librosa" || \
    { echo "VibeVoice cannot import its packages (custom voices will fail). See ${LOG_DIR}/provisioning-vibetts.log." >> "${ISSUES_FILE}"; return 1; }

  provisioning_vibevoice_service
}

provisioning_vibevoice_service() {
  # Run with `uvicorn app:app --host 127.0.0.1` rather than `python app.py`:
  # the module-level uvicorn.run() at the bottom of app.py binds 0.0.0.0, and
  # going through the CLI overrides it without editing the file, so the checkout
  # stays clean and re-pulls don't conflict.
  cat > /opt/supervisor-scripts/vibevoice.sh <<EOF
#!/bin/bash
# VibeVoiceTTS for the ListingVideos pipeline (custom-avatar voices).
# Internal only: bound to 127.0.0.1, never 0.0.0.0 (8000 is publicly mapped and
# this app has no auth).
utils=/opt/supervisor-scripts/utils
. "\${utils}/logging.sh"
. "\${utils}/environment.sh"
cd ${VIBETTS_DIR}
# Pipeline .venv supplies torch (cu130, Blackwell); .deps overlays the
# VibeVoice-specific pins (transformers 4.51.3, accelerate 1.6.0, diffusers,
# fastapi, uvicorn, peft).
export PYTHONPATH=${VIBETTS_DIR}/.deps
pty ${PIPELINE_DIR}/.venv/bin/python -m uvicorn app:app --host 127.0.0.1 --port 8000 2>&1
EOF
  chmod +x /opt/supervisor-scripts/vibevoice.sh
  cat > /etc/supervisor/conf.d/vibevoice.conf <<'EOF'
[program:vibevoice]
environment=PROC_NAME="%(program_name)s"
command=/opt/supervisor-scripts/vibevoice.sh
autostart=true
autorestart=true
stopasgroup=true
killasgroup=true
stdout_logfile=/dev/stdout
redirect_stderr=true
stdout_logfile_maxbytes=0
EOF
  # Picks this up even if the Comfy worker block never runs.
  supervisorctl reread && supervisorctl update
}

provisioning_rsi_hosts_service() {
  # rsi.squareyards.com (listing API) returns 403 from Akamai for vast IPs, so it
  # goes through the PC: /etc/hosts -> 127.0.0.1, where the PC's tunnel (window 6
  # of pc/start_server_links.bat) listens on 80/443. Docker rewrites /etc/hosts on
  # every container restart, so a supervisor loop keeps the lines there.
  cat > /opt/supervisor-scripts/rsi_hosts.sh <<'EOF'
#!/bin/bash
# Points rsi.squareyards.com at the PC tunnel on 127.0.0.1:80/443. Re-adds the
# lines at boot and checks again every 60 s.
# Append only: /etc/hosts is a Docker bind mount, and sed -i (rename) fails on it.
utils=/opt/supervisor-scripts/utils
. "${utils}/logging.sh"
while true; do
  for ip in 127.0.0.1 ::1; do
    if ! grep -qE "^${ip}[[:space:]]+rsi\.squareyards\.com([[:space:]]|$)" /etc/hosts; then
      printf '%s\trsi.squareyards.com\n' "${ip}" >> /etc/hosts
      echo "[$(date '+%F %T')] added ${ip} rsi.squareyards.com to /etc/hosts"
    fi
  done
  sleep 60
done
EOF
  chmod +x /opt/supervisor-scripts/rsi_hosts.sh
  cat > /etc/supervisor/conf.d/rsi_hosts.conf <<'EOF'
[program:rsi_hosts]
; Keeps rsi.squareyards.com -> 127.0.0.1 in /etc/hosts (PC tunnel; Akamai blocks this IP).
environment=PROC_NAME="%(program_name)s"
command=/opt/supervisor-scripts/rsi_hosts.sh
autostart=true
autorestart=true
stdout_logfile=/dev/stdout
redirect_stderr=true
stdout_logfile_maxbytes=0
EOF
  supervisorctl reread && supervisorctl update
}

provisioning_comfy_workers() {
  # Two extra instances for COMFY_ENDPOINT_2/3. Loopback only: with
  # ENABLE_AUTH=false a --listen on a published port is an unauthenticated
  # ComfyUI, which is arbitrary file write plus arbitrary code via custom nodes.
  [ "${COMFY_WORKERS}" = "2" ] || { log "COMFY_WORKERS=${COMFY_WORKERS}: single ComfyUI on 18188, no extra instances"; return 0; }
  local port
  for port in 5000 5001; do
    cat > "/etc/supervisor/conf.d/comfyui-${port}.conf" <<EOF
[program:comfyui-${port}]
environment=PROC_NAME="%(program_name)s"
command=/venv/main/bin/python main.py --listen 127.0.0.1 --port ${port}
directory=${COMFYUI_DIR}
autostart=true
autorestart=unexpected
stdout_logfile=/dev/stdout
redirect_stderr=true
stdout_logfile_maxbytes=0
EOF
  done
  # No --use-sage-attention: it aborts startup when sageattention is not
  # importable, and the Sage choice now lives inside the workflows.
  # To open either in a browser, prefer an SSH tunnel over publishing the port:
  #   ssh -p $VAST_TCP_PORT_22 -L 5000:127.0.0.1:5000 root@$PUBLIC_IPADDR
  supervisorctl reread && supervisorctl update
}

provisioning_healthcheck() {
  local port ok=1 ports="18188"
  if [ "${COMFY_WORKERS}" = "2" ]; then ports="18188 5000 5001"; fi
  for port in ${ports}; do
    if curl -sf --max-time 20 "http://127.0.0.1:${port}/system_stats" > /dev/null; then
      log "comfyui ${port}: up"
    else
      log "comfyui ${port}: NOT answering /system_stats"
      echo "ComfyUI on ${port} did not answer /system_stats after provisioning." >> "${ISSUES_FILE}"
      ok=0
    fi
  done
  # VibeVoice exposes exactly one route, POST /generate — there is no /health,
  # so any HTTP answer (a 404 included) means uvicorn is up. It loads a 7 B
  # model at startup, so allow a couple of minutes before calling it dead.
  local i code=000
  for i in $(seq 1 24); do
    code=$(curl -s -o /dev/null -m 5 -w '%{http_code}' http://127.0.0.1:8000/ 2>/dev/null || echo 000)
    [ "${code}" != "000" ] && break
    sleep 10
  done
  if [ "${code}" != "000" ]; then
    log "vibetts 8000: up (HTTP ${code}; /generate is the only route)"
  else
    log "vibetts 8000: NOT listening"
    echo "VibeVoiceTTS did not come up on 127.0.0.1:8000 — read /var/log/portal/vibevoice.log (model load takes ~2 min)." >> "${ISSUES_FILE}"
    ok=0
  fi
  # Any class_type the workflows need but no pack provides is a pack that
  # failed to import — read /var/log/portal/comfyui.log rather than reinstalling.
  python3 - <<'PY' || true
import json, os, urllib.request
try:
    oi = json.load(urllib.request.urlopen("http://127.0.0.1:18188/object_info", timeout=120))
except Exception as e:
    print("healthcheck: object_info unreachable:", e); raise SystemExit
bad = 0
d = "/workspace/ListingVideos-LS/ComfyUI/Workflows"
if not os.path.isdir(d):
    raise SystemExit
for fn in sorted(os.listdir(d)):
    if not fn.endswith(".json"):
        continue
    need = {n["class_type"] for n in json.load(open(os.path.join(d, fn))).values()}
    miss = sorted(need - set(oi))
    print(f"healthcheck {fn}: {len(need)} types, missing {miss}")
    bad += len(miss)
if bad:
    open("/workspace/PROVISIONING_ISSUES.txt", "a").write(
        f"{bad} workflow class_type(s) had no live node after provisioning.\n")
PY
  return $ok
}

# =============================================================================
# Entry
# =============================================================================
function provisioning_start() {
  : > "${STATUS_FILE}"
  : > "${ISSUES_FILE}"
  rm -f /etc/supervisor/conf.d/cron.conf 2>/dev/null || true

  log "=== ListingVideos-LS Custom Server provisioning ==="
  provisioning_check_disk
  provisioning_apt
  provisioning_comfyui

  group models   provisioning_models    &
  group nodes    provisioning_nodes     &
  group pipeline provisioning_pipeline_repo
  wait

  group vibetts  provisioning_vibetts
  provisioning_rsi_hosts_service
  provisioning_comfy_workers

  sleep 20
  group health   provisioning_healthcheck
  wait

  log "=== summary ==="
  sort "${STATUS_FILE}" || true
  if [ -s "${ISSUES_FILE}" ]; then
    log "!!! provisioning completed WITH ISSUES — read ${ISSUES_FILE} before running anything"
    sed 's/^/    /' "${ISSUES_FILE}"
  else
    log "provisioning completed clean"
  fi
  log "=== end ==="
}

# Deliberate: exit 0 even when a group failed. A non-zero exit here means the
# provisioner never writes /.provisioning_complete, and both Comfy services wait
# on that flag — so one dead URL would leave the box presenting as "ComfyUI is
# broken" instead of telling you which download failed. Failures are reported in
# PROVISIONING_ISSUES.txt and the portal log.
if [[ ! -f /.noprovisioning ]]; then
  provisioning_start
fi
