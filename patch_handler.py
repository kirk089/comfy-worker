"""Patch worker-comfyui's handler so it also returns video and audio outputs.

The stock handler only collects outputs that a node reports under "images".
VideoHelperSuite's Video Combine (and nodes built like it) report their files
under "gifs", and audio nodes under "audio", so those files were dropped.
This patch makes the handler collect files from all of these keys. They are
returned in the same "images" list as before (base64, or S3 URLs when
BUCKET_ENDPOINT_URL is set), so the response format doesn't change; each entry's
filename shows what it is (e.g. .mp4).

It also adds a BUCKET_NAME environment variable, so S3 uploads go to the bucket
you choose on any S3-compatible provider.

Usage (at image build time):  python3 patch_handler.py /handler.py
Fails the build if the handler code doesn't look as expected.
"""
import sys

MEDIA_KEYS = '("images", "gifs", "videos", "audio")'

path = sys.argv[1]
src = open(path, encoding="utf-8").read()

if "PATCHED_MEDIA_KEYS" in src:
    print("handler already patched")
    sys.exit(0)

replacements = [
    # 1. Loop over every media key instead of only "images"
    (
        '            if "images" in node_output:\n'
        '                print(\n'
        '                    f"worker-comfyui - Node {node_id} contains {len(node_output[\'images\'])} image(s)"\n'
        '                )\n'
        '                for image_info in node_output["images"]:\n',
        f'            for media_key in {MEDIA_KEYS}:  # PATCHED_MEDIA_KEYS\n'
        '              if not isinstance(node_output.get(media_key), list):\n'
        '                continue\n'
        '              print(\n'
        '                  f"worker-comfyui - Node {node_id} contains {len(node_output[media_key])} {media_key} file(s)"\n'
        '              )\n'
        '              if True:\n'
        '                for image_info in node_output[media_key]:\n'
        '                    if not isinstance(image_info, dict):\n'
        '                        continue\n',
    ),
    # 2. Upload into the bucket named in BUCKET_NAME. Without it, RunPod's helper
    #    uses a bucket named after the current month (e.g. "12-26"), which only
    #    works on AWS-style URLs that already contain the bucket name.
    (
        '                                s3_url = rp_upload.upload_image(job_id, temp_file_path)\n',
        '                                s3_url = rp_upload.upload_image(\n'
        '                                    job_id, temp_file_path,\n'
        '                                    bucket_name=os.environ.get("BUCKET_NAME") or None,\n'
        '                                )\n',
    ),
    # 3. Don't warn about the keys that are now handled
    (
        '            other_keys = [k for k in node_output.keys() if k != "images"]\n',
        f'            other_keys = [k for k in node_output.keys() if k not in {MEDIA_KEYS} + ("animated",)]\n',
    ),
]

for old, new in replacements:
    count = src.count(old)
    if count != 1:
        sys.exit(f"patch_handler: expected 1 match, found {count}. "
                 "The base image's handler.py has changed; the patch needs updating.")
    src = src.replace(old, new)

compile(src, path, "exec")  # fail the build on a syntax error
open(path, "w", encoding="utf-8").write(src)
print("handler patched: now returns", MEDIA_KEYS)
