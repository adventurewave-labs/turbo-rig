import { closeSync, constants, fstatSync, openSync, readFileSync } from 'node:fs';
import { WASI } from 'node:wasi';

function fail(status, reason, code) {
  console.log(JSON.stringify({ schema: 'rig.release-verifier/v1', status, reason }));
  process.exitCode = code;
}

async function main(archive, expected, modulePath) {
  let fd;
  try {
    fd = openSync(archive, constants.O_RDONLY | constants.O_NONBLOCK);
    if (!fstatSync(fd).isFile()) {
      return fail('input_error', 'artifact_is_not_a_regular_file', 2);
    }

    // The release job builds this trusted module from the tagged source.
    const wasi = new WASI({
      version: 'preview1',
      args: ['rig-release-verifier', expected],
      env: {},
      preopens: {},
      stdin: fd,
      returnOnExit: true,
    });
    const { instance } = await WebAssembly.instantiate(
      readFileSync(modulePath),
      wasi.getImportObject(),
    );
    process.exitCode = wasi.start(instance);
  } catch {
    if (fd === undefined) return fail('input_error', 'artifact_open_failed', 2);
    return fail('runtime_error', 'verifier_runtime_failed', 3);
  } finally {
    if (fd !== undefined) closeSync(fd);
  }
}

const args = process.argv.slice(2);
if (args.length === 3) {
  await main(...args);
} else {
  fail('input_error', 'expected_archive_digest_and_wasm', 2);
}
