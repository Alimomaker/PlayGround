#!/usr/bin/env bash
set -Eeuo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PORT="${PORT:-3000}"
[[ "$PORT" =~ ^[0-9]+$ ]] || { echo "PORT must be numeric: $PORT" >&2; exit 1; }

cd "$PROJECT_DIR"

package_file="$PROJECT_DIR/package.json"
static_dir="$PROJECT_DIR"
if [[ -f "$package_file" ]]; then
  if [[ -f "$PROJECT_DIR/package-lock.json" ]]; then
    /usr/bin/time -p npm ci --no-audit --no-fund
  else
    /usr/bin/time -p npm install --no-audit --no-fund
  fi

  has_build="$(/usr/bin/time -p node -e 'const p=require(process.argv[1]); process.stdout.write(p.scripts?.build ? "yes" : "no")' "$package_file")"
  if [[ "$has_build" == yes ]]; then
    /usr/bin/time -p npm run build
    if [[ -f "$PROJECT_DIR/dist/index.html" ]]; then
      static_dir="$PROJECT_DIR/dist"
    elif [[ -f "$PROJECT_DIR/build/index.html" ]]; then
      static_dir="$PROJECT_DIR/build"
    elif [[ -f "$PROJECT_DIR/out/index.html" ]]; then
      static_dir="$PROJECT_DIR/out"
    elif [[ -f "$PROJECT_DIR/index.html" ]]; then
      static_dir="$PROJECT_DIR"
    else
      echo 'Build completed, but no index.html was found in dist/, build/, out/, or the project root.' >&2
      exit 1
    fi
  elif [[ -f "$PROJECT_DIR/index.html" ]]; then
    static_dir="$PROJECT_DIR"
  else
    echo 'package.json has no build script and the project has no index.html.' >&2
    exit 1
  fi
elif [[ ! -f "$PROJECT_DIR/index.html" ]]; then
  echo "No static index.html or package.json found in $PROJECT_DIR; there is no app to serve." >&2
  exit 1
fi

case "$static_dir/" in
  "$PROJECT_DIR/"*) ;;
  *) echo "Static output must stay inside the project directory: $static_dir" >&2; exit 1 ;;
esac

metadata_dir="${RUNNER_TEMP:?RUNNER_TEMP must point to the worker temporary directory}/omgithub-web"
/usr/bin/time -p mkdir -p "$metadata_dir"
/usr/bin/time -p node -e 'const fs=require("node:fs"); const path=require("node:path"); const [file, project, directory]=process.argv.slice(1); fs.writeFileSync(file, JSON.stringify({project:path.resolve(project),directory:path.resolve(directory)})+"\n")' \
  "$metadata_dir/deployment-output.json" "$PROJECT_DIR" "$static_dir"

export STATIC_DIR="$static_dir" PORT
/usr/bin/time -p node --input-type=module <<'NODE'
import { createServer } from 'node:http';
import { readFile, stat } from 'node:fs/promises';
import { extname, resolve, sep } from 'node:path';

const root = resolve(process.env.STATIC_DIR);
const mime = {
  '.html': 'text/html; charset=utf-8', '.js': 'text/javascript; charset=utf-8',
  '.mjs': 'text/javascript; charset=utf-8', '.css': 'text/css; charset=utf-8',
  '.json': 'application/json; charset=utf-8', '.svg': 'image/svg+xml',
  '.png': 'image/png', '.jpg': 'image/jpeg', '.jpeg': 'image/jpeg',
  '.webp': 'image/webp', '.ico': 'image/x-icon', '.woff': 'font/woff',
  '.woff2': 'font/woff2', '.glb': 'model/gltf-binary', '.wasm': 'application/wasm'
};
const server = createServer(async (req, res) => {
  try {
    const pathname = decodeURIComponent(new URL(req.url, 'http://localhost').pathname);
    let file = resolve(root, `.${pathname}`);
    if (file !== root && !file.startsWith(root + sep)) {
      res.writeHead(403).end('Forbidden');
      return;
    }
    try {
      if ((await stat(file)).isDirectory()) file = resolve(file, 'index.html');
      const body = await readFile(file);
      res.writeHead(200, { 'Content-Type': mime[extname(file).toLowerCase()] || 'application/octet-stream', 'Cache-Control': 'no-cache' });
      res.end(body);
    } catch (error) {
      if (error.code !== 'ENOENT' && error.code !== 'ENOTDIR') throw error;
      const fallback = resolve(root, 'index.html');
      res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'no-cache' });
      res.end(await readFile(fallback));
    }
  } catch (error) {
    console.error(error);
    res.writeHead(500).end('Internal server error');
  }
});
server.listen(Number(process.env.PORT), '0.0.0.0', () => {
  console.log(`Serving ${root} on 0.0.0.0:${process.env.PORT}`);
});
for (const signal of ['SIGINT', 'SIGTERM']) process.on(signal, () => server.close(() => process.exit(0)));
NODE
