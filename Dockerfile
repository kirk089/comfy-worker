# ---------------------------------------------------------------------------
# Build stage: llama-cpp-python with CUDA, for DaSiWa's GGUF LLM nodes.
# PyPI only ships it as source, and the worker image has no compiler, so it is
# compiled here and only the finished wheel is copied into the worker image.
# Same Ubuntu 24.04 / Python 3.12 / CUDA 12.8 as the worker base image, so the
# wheel uses the CUDA 12.8 runtime libraries that image already has.
# CUDA_ARCHS: 120 = RTX 5090 / RTX PRO 6000 (Blackwell). Add more, separated
# by ";", e.g. "89;120", if the endpoint ever uses other GPUs.
# ---------------------------------------------------------------------------
FROM nvidia/cuda:12.8.1-devel-ubuntu24.04 AS llama-build
ARG LLAMA_CPP_PYTHON_VERSION=0.3.38
ARG CUDA_ARCHS=120
RUN apt-get update && \
    apt-get install -y --no-install-recommends python3 python3-dev python3-venv build-essential git && \
    rm -rf /var/lib/apt/lists/*
RUN python3 -m venv /b && /b/bin/pip install -q --upgrade pip wheel
RUN CMAKE_ARGS="-DGGML_CUDA=on -DGGML_NATIVE=OFF -DLLAMA_OPENSSL=OFF -DCMAKE_CUDA_ARCHITECTURES=${CUDA_ARCHS}" \
    CMAKE_BUILD_PARALLEL_LEVEL="$(nproc)" \
    /b/bin/pip wheel --no-deps --no-cache-dir -w /wheels "llama-cpp-python==${LLAMA_CPP_PYTHON_VERSION}" && \
    ls -la /wheels

# ---------------------------------------------------------------------------
# Worker image
# ---------------------------------------------------------------------------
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
    printf 'torch==%s\ntorchvision==%s\ntorchaudio==%s\ntransformers>=4.50.3,<5\nhuggingface-hub<1.0\n' "$TORCH_VERSION" "$TORCHVISION_VERSION" "$TORCHAUDIO_VERSION" > /tmp/pins.txt; \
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

# 2. DaSiWa nodes: cloned instead, so its requirements can be trimmed first.
#    llama-cpp-python is left out here because it is built in the llama-build
#    stage above and installed in step 3b. nvidia-vfx only ships as source and
#    amd-adlx is Windows-only, so DaSiWa's RTX upscale / frame-generation nodes
#    are unavailable.
RUN git clone --depth 1 https://github.com/darksidewalker/ComfyUI-DaSiWa-Nodes.git \
        /comfyui/custom_nodes/ComfyUI-DaSiWa-Nodes && \
    cd /comfyui/custom_nodes/ComfyUI-DaSiWa-Nodes && \
    grep -viE '^\s*(nvidia-vfx|llama-cpp-python|amd-adlx)' requirements.txt > req.tmp && \
    mv req.tmp requirements.txt

# 3. Install every pack's Python deps into /opt/venv (the env ComfyUI runs from),
#    without letting any pack change torch or break transformers.
RUN printf 'torch==%s\ntorchvision==%s\ntorchaudio==%s\ntransformers>=4.50.3,<5\nhuggingface-hub<1.0\n' "$TORCH_VERSION" "$TORCHVISION_VERSION" "$TORCHAUDIO_VERSION" > /tmp/pins.txt && \
    for r in /comfyui/custom_nodes/*/requirements.txt; do \
      echo "== $r"; \
      uv pip install --python /opt/venv/bin/python -c /tmp/pins.txt -r "$r" || echo "!! FAILED: $r"; \
    done && \
    # Several packs each pull a different OpenCV build; they overwrite each other.
    # Keep one build that covers all of them (LayerStyle needs the contrib modules).
    (uv pip uninstall --python /opt/venv/bin/python \
        opencv-python opencv-python-headless opencv-contrib-python opencv-contrib-python-headless || true) && \
    uv pip install --python /opt/venv/bin/python -c /tmp/pins.txt opencv-contrib-python-headless

# 3b. llama-cpp-python (CUDA build from the llama-build stage) for DaSiWa's
#     GGUF LLM nodes. The build fails here if any library it needs is missing;
#     libcuda.so.1 is the exception, since it comes from the host GPU driver.
COPY --from=llama-build /wheels /tmp/llama-wheels
RUN set -e; \
    uv pip install --python /opt/venv/bin/python -c /tmp/pins.txt /tmp/llama-wheels/*.whl; \
    rm -rf /tmp/llama-wheels; \
    d=/opt/venv/lib/python3.12/site-packages/llama_cpp/lib; ls "$d"; \
    ls "$d" | grep -q ggml-cuda || { echo "!! llama.cpp was built without CUDA"; exit 1; }; \
    missing=$(for f in "$d"/*.so*; do ldd "$f" | grep "not found" || true; done | grep -v "libcuda.so.1" || true); \
    if [ -n "$missing" ]; then echo "!! missing libraries:"; echo "$missing"; exit 1; fi; \
    echo "llama-cpp-python CUDA build OK"

# 4. Read models from the network volume using the normal folder names
COPY extra_model_paths.yaml /comfyui/extra_model_paths.yaml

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
