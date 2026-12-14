#!/usr/bin/env python
"""serve_web.py -- 本地服务 HTML5 bundle（artifacts/web），供浏览器实测。

用法：
    python -I scripts/serve_web.py                 # 默认 127.0.0.1:8000 服务 artifacts/web
    python -I scripts/serve_web.py --port 8080
    python -I scripts/serve_web.py --dir 其他目录

- HTML5 bundle 不能用 file:// 打开（官方手册），必须经 HTTP 服务。
- 显式注册 application/wasm MIME：缺它时 wasm 流式编译失败（可回退但更慢）。
- 仅监听 127.0.0.1，不做任何外部发布。
"""

import argparse
import mimetypes
import os
import sys
from functools import partial
from http.server import HTTPServer, SimpleHTTPRequestHandler

sys.stdout.reconfigure(encoding="utf-8", errors="replace")
sys.stderr.reconfigure(encoding="utf-8", errors="replace")

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--dir", default=os.path.join(ROOT, "artifacts", "web"),
                        help="bundle 目录（默认 artifacts/web）")
    parser.add_argument("--port", type=int, default=8000)
    args = parser.parse_args()

    if not os.path.isfile(os.path.join(args.dir, "index.html")):
        sys.stderr.write("目录缺少 index.html：%s\n请先运行 "
                         "python -I scripts/build_example.py --web\n" % args.dir)
        return 2

    mimetypes.add_type("application/wasm", ".wasm")
    handler = partial(SimpleHTTPRequestHandler, directory=args.dir)

    url = "http://127.0.0.1:%d/" % args.port
    print("服务目录：%s" % args.dir)
    print("本地访问：%s（Ctrl+C 停止）" % url)
    try:
        httpd = HTTPServer(("127.0.0.1", args.port), handler)
    except OSError as exc:
        sys.stderr.write("端口 %d 被占用：%s\n（换端口：--port 8080）\n"
                         % (args.port, exc))
        return 2
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        print("\n已停止。")
    return 0


if __name__ == "__main__":
    sys.exit(main())
