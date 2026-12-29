FROM runpod/worker-comfyui:5.10.0-base

# 0. Upgrade ComfyUI itself. The base image ships ComfyUI 0.34.0, which is too
#    old for MOSS-Image (CLIP type "moss_image"), MiniMax H3, Krea2 etc.
#    Change COMFYUI_TAG to move to another release.
ARG COMFYUI_TAG=v0.49.3

# PyTorch. The base image ships torch 2.11 built for CUDA 12.8, which makes
# ComfyUI fall back to slow "eager" kernels (int8 etc.). These PyPI builds use
# CUDA 13.2 and need a host driver >= 580, so the endpoint must be limited to
# CUDA 13.x hosts (Endpoint settings -> Advanced -> CUDA versions).
# To go back: 2.11.0 / 0.26.0 / 2.11.0 and TORCH_INDEX=https://download.pytorch.org/whl/cu128
ARG TORCH_VERSION=2.15.0
ARG TORCHVISION_VERSION=0.29.2
ARG TORCHAUDIO_VERSION=2.11.1
ARG TORCH_INDEX=https://pypi.org/simple
RUN set -e; cd /comfyui; \
    if [ -d .git ]; then \
      git fetch --depth 1 https://github.com/comfyanonymous/ComfyUI.git \
        "refs/tags/${COMFYUI_TAG}:refs/tags/${COMFYUI_TAG}" && \
      git checkout -f "${COMFYUI_TAG}"; \
    else \
      echo "No git checkout found; unpacking the release over /comfyui"; \
      wget -qO- "https://github.com/comfyanonymous/ComfyUI/archive/refs/tags/${COMFYUI_TAG}.tar.gz" \
        | tar xz --strip-components=1 -C /comfyui; \
    fi; \
    printf 'torch==%s\ntorchvision==%s\ntorchaudio==%s\ntransformers>=4.50.3,<5\nhuggingface-hub<1.0\nnumpy<=2.3.2\n' "$TORCH_VERSION" "$TORCHVISION_VERSION" "$TORCHAUDIO_VERSION" > /tmp/pins.txt; \
    uv pip install --python /opt/venv/bin/python --index-url "$TORCH_INDEX" \
      "torch==$TORCH_VERSION" "torchvision==$TORCHVISION_VERSION" "torchaudio==$TORCHAUDIO_VERSION"; \
    uv pip install --python /opt/venv/bin/python -c /tmp/pins.txt -r /comfyui/requirements.txt; \
    /opt/venv/bin/python -c "import torch; print('torch', torch.__version__, 'CUDA', torch.version.cuda)"; \
    cd /comfyui && /opt/venv/bin/python -c "import comfyui_version as v; print('ComfyUI version:', v.__version__)"

# 1. Custom node packs from the Comfy Registry
RUN comfy-node-install \
    comfyui-kjnodes \
    comfyui-custom-scripts \
    comfyui-videohelpersuite \
    comfyui-easy-use \
    comfyui_essentials \
    comfyui_layerstyle \
    comfyui-impact-pack \
    comfyui-impact-subpack \
    comfyui-lora-manager \
    rgthree-comfy \
    masquerade-nodes-comfyui \
    comfyui_fearnworksnodes \
    RES4LYF

# 1b. krea2edit from GitHub at a pinned release. The Comfy Registry only had
#     v1.2.3, which ignores newer workflow inputs (target_latent, ref_position).
#     To update, change the tag to a newer release from
#     https://github.com/lbouaraba/comfyui-krea2edit/tags
ARG KREA2EDIT_TAG=v2.0.0
RUN git clone --depth 1 --branch "${KREA2EDIT_TAG}" \
        https://github.com/lbouaraba/comfyui-krea2edit.git /comfyui/custom_nodes/comfyui-krea2edit && \
    grep -m1 '^version' /comfyui/custom_nodes/comfyui-krea2edit/pyproject.toml

# 1c. More node packs straight from GitHub, pinned to a commit so a rebuild
#     can't pull in an untested change. Their requirements.txt files (if any)
#     are installed in step 3.
#     To update one, replace its commit hash with a newer one from GitHub.
RUN set -e; cd /comfyui/custom_nodes; \
    for spec in \
      "https://github.com/artfat-creator/ComfyUI-Artfat-Resolution.git 68c054434dd5ae594b92540d76dddf56e6133ca4" \
      "https://github.com/cicalooo/ComfyUI-H3-PowerLoraStack.git 016b4b3f9ff1580bc31272dc82f986a7e47af8db" \
      "https://github.com/artfat-creator/comfyui-artfat-h3-sigmas-lite.git 8ab0ded98f01c322eaded69f7f15e147c2c012e2" \
      "https://github.com/artfat-creator/artfat-comfyui-llm-prompter-v2.git c3118d70bdd86a2a7f49319cf60f81ee266d0193" \
      "https://github.com/city96/ComfyUI-GGUF.git 6ea2651e7df66d7585f6ffee804b20e92fb38b8a" \
      "https://github.com/1038lab/ComfyUI-RMBG.git dfab7036c4e295ab37d67d39b76e2bf06205cea7" \
      "https://github.com/LBH-123-AI/Comfyui_Minimax_h3_latent_Upscaler.git f34cadb19f10fee7e36091b690cac39b4eb40573" \
    ; do \
      set -- $spec; d=$(basename "$1" .git); \
      git clone -q "$1" "$d"; git -C "$d" checkout -q "$2"; \
      echo "$d @ $(git -C "$d" rev-parse --short HEAD)"; \
    done

# 2. DaSiWa nodes: cloned instead, so its requirements can be trimmed first.
#    llama-cpp-python is left out here because a prebuilt CUDA wheel is
#    installed in step 3b. nvidia-vfx only ships as source and
#    amd-adlx is Windows-only, so DaSiWa's RTX upscale / frame-generation nodes
#    are unavailable.
RUN git clone --depth 1 https://github.com/darksidewalker/ComfyUI-DaSiWa-Nodes.git \
        /comfyui/custom_nodes/ComfyUI-DaSiWa-Nodes && \
    cd /comfyui/custom_nodes/ComfyUI-DaSiWa-Nodes && \
    grep -viE '^\s*(nvidia-vfx|llama-cpp-python|amd-adlx)' requirements.txt > req.tmp && \
    mv req.tmp requirements.txt

# 3. Install every pack's Python deps into /opt/venv (the env ComfyUI runs from),
#    without letting any pack change torch or break transformers.
RUN printf 'torch==%s\ntorchvision==%s\ntorchaudio==%s\ntransformers>=4.50.3,<5\nhuggingface-hub<1.0\nnumpy<=2.3.2\n' "$TORCH_VERSION" "$TORCHVISION_VERSION" "$TORCHAUDIO_VERSION" > /tmp/pins.txt && \
    for r in /comfyui/custom_nodes/*/requirements.txt; do \
      echo "== $r"; \
      uv pip install --python /opt/venv/bin/python -c /tmp/pins.txt -r "$r" || echo "!! FAILED: $r"; \
    done && \
    # Several packs each pull a different OpenCV build; they overwrite each other.
    # Keep one build that covers all of them (LayerStyle needs the contrib modules).
    (uv pip uninstall --python /opt/venv/bin/python \
        opencv-python opencv-python-headless opencv-contrib-python opencv-contrib-python-headless || true) && \
    uv pip install --python /opt/venv/bin/python -c /tmp/pins.txt opencv-contrib-python-headless

# 3b. llama-cpp-python for the GGUF LLM nodes (DaSiWa LLM, Artfat LLM Prompter v2).
#     Prebuilt Linux CUDA wheel from JamePeng's fork, the build the Artfat
#     prompter targets: it has the Qwen3.5 / Qwen3-VL chat handlers the official
#     package lacks, and keeps the MTMDChatHandler DaSiWa uses. The cu132 build
#     matches torch's CUDA 13.2; its CUDA libraries come from torch's pip
#     packages, so their folder is registered with the system linker. The build
#     fails here if any library is missing (except libcuda.so.1, which comes
#     from the host GPU driver).
#     It requires numpy<=2.3.2, so that cap is in the shared pins (/tmp/pins.txt).
#     Releases: https://github.com/JamePeng/llama-cpp-python/releases
ARG LLAMA_CPP_VERSION=0.4.11
ARG LLAMA_CPP_RELEASE=v0.4.11-cu132-linux-20261219
ARG LLAMA_CPP_CU=cu132
RUN set -e; \
    whl="llama_cpp_python-${LLAMA_CPP_VERSION}+${LLAMA_CPP_CU}-cp312-cp312-linux_x86_64.whl"; \
    wget -q -O "/tmp/$whl" "https://github.com/JamePeng/llama-cpp-python/releases/download/${LLAMA_CPP_RELEASE}/$whl"; \
    uv pip install --python /opt/venv/bin/python -c /tmp/pins.txt "/tmp/$whl"; \
    rm -f "/tmp/$whl"; \
    cudart=$(find /opt/venv/lib/python3.12/site-packages/nvidia -name 'libcudart.so.13*' | head -1); \
    [ -n "$cudart" ] || { echo "!! torch's CUDA 13 runtime library not found"; exit 1; }; \
    for so in libcudart.so.13 libcublas.so.13 libcublasLt.so.13; do \
      f=$(find /opt/venv/lib/python3.12/site-packages/nvidia -name "$so*" | head -1); \
      [ -n "$f" ] && dirname "$f"; \
    done | sort -u > /etc/ld.so.conf.d/torch-cuda13.conf; \
    cat /etc/ld.so.conf.d/torch-cuda13.conf; ldconfig; \
    d=/opt/venv/lib/python3.12/site-packages/llama_cpp/lib; \
    ls "$d" | grep -q ggml-cuda || { echo "!! llama-cpp-python has no CUDA backend"; exit 1; }; \
    missing=$(for f in "$d"/*.so*; do ldd "$f" | grep "not found" || true; done | grep -v "libcuda.so.1" | sort -u || true); \
    if [ -n "$missing" ]; then echo "!! missing libraries:"; echo "$missing"; exit 1; fi; \
    /opt/venv/bin/python -c "import importlib.metadata as m; print('llama-cpp-python', m.version('llama-cpp-python'), 'CUDA OK')"

# 4. Read models from the network volume using the normal folder names
COPY extra_model_paths.yaml /comfyui/extra_model_paths.yaml
# Some nodes ignore that file and use ComfyUI/models/<folder> directly (LLM: Artfat,
# Florence-2; the rest: ComfyUI-RMBG, which downloads its models on first use), so
# point those folders at the network volume. The folders must exist when ComfyUI
# starts, so /start.sh creates them first.
RUN set -e; dirs="LLM RMBG SAM sam2 sam3 grounding-dino"; \
    for d in $dirs; do rm -rf "/comfyui/models/$d"; ln -s "/runpod-volume/models/$d" "/comfyui/models/$d"; done; \
    head -1 /start.sh | grep -q '^#!'; \
    sed -i "1a for d in $dirs; do mkdir -p \"/runpod-volume/models/\$d\"; done" /start.sh; \
    bash -n /start.sh; sed -n 1,3p /start.sh

# 5. Impact Subpack: older .pt detector models (e.g. face_yolov8m.pt) are blocked
#    from loading unless their filename is listed in this whitelist
COPY model-whitelist.txt /comfyui/user/default/ComfyUI-Impact-Subpack/model-whitelist.txt

# 6. Return video and audio outputs too (Video Combine etc.), not just images.
#    The build fails if the base image's handler doesn't match the patch.
COPY patch_handler.py /tmp/patch_handler.py
RUN python3 /tmp/patch_handler.py /handler.py && rm /tmp/patch_handler.py

# 7. LoRA Manager: keep its settings and hash cache on the network volume, so it
#    doesn't start from scratch on every cold start
ENV LORA_MANAGER_SETTINGS_DIR=/runpod-volume/lora-manager
