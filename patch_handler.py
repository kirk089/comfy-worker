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

Input files can be links as well as base64: in "images", each entry's "image" may
be an http(s) URL (e.g. a presigned S3 link) or s3://bucket/path, which is read
with the endpoint's own BUCKET_* keys.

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

FETCH_HELPER = '''def _fetch_input_file(source):
    """Download an input file from an http(s) URL or s3://bucket/path."""
    # Error texts leave out the URL: a presigned link works like a password.
    if source.lower().startswith("s3://"):
        bucket, _, key = source[5:].partition("/")
        if not bucket or not key:
            raise ValueError("s3 input must look like s3://bucket/path")
        client, _ = rp_upload.get_boto_client()
        if client is None:
            raise ValueError("s3:// inputs need the BUCKET_* environment variables on the endpoint")
        try:
            return client.get_object(Bucket=bucket, Key=key)["Body"].read()
        except Exception as e:
            code = getattr(e, "response", {}).get("Error", {}).get("Code") or type(e).__name__
            raise ValueError(f"could not read s3://{bucket}/{key} ({code})") from None
    try:
        r = requests.get(source, timeout=(15, 120))
    except requests.RequestException as e:
        raise ValueError(f"could not download the link ({type(e).__name__})") from None
    if r.status_code != 200:
        raise ValueError(f"the link returned HTTP {r.status_code} (expired or wrong?)")
    return r.content


'''

replacements = [
    # 0. Accept links as input files, not only base64
    ("def upload_images(images):\n", FETCH_HELPER + "def upload_images(images):\n"),
    (
        '            if "," in image_data_uri:\n',
        '            is_link = image_data_uri.lower().startswith(("http://", "https://", "s3://"))\n'
        '            if is_link:\n'
        '                base64_data = None\n'
        '            elif "," in image_data_uri:\n',
    ),
    (
        '            blob = base64.b64decode(base64_data)  # Decode the cleaned data\n',
        '            blob = _fetch_input_file(image_data_uri) if is_link else base64.b64decode(base64_data)\n',
    ),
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
