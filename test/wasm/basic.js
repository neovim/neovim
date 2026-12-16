// Runs nvim.wasm under Node.js and performs some basic checks in Lua.
//
// Usage: node test/wasm/basic.js build-wasm/nvim.js

const path = require('path');

const lua = `
  local buf = vim.api.nvim_create_buf(false, true)
  -- TODO: libghostty pages need memory.grow: https://github.com/neovim/neovim/issues/43229
  -- vim.api.nvim_open_term(buf, {})
  -- assert(vim.bo[buf].buftype == 'terminal')
  print('ok')
`;

async function main() {
  const nvimJs = path.resolve(process.argv[2]);
  const createNvim = require(nvimJs);
  const nvim = await createNvim({
    noInitialRun: true,
    locateFile: (f) => path.join(path.dirname(nvimJs), f), // "nvim.data" => "build-wasm/nvim.data"
    preRun: [
      (m) => {
        m.ENV.HOME = '/home/user';
        m.ENV.VIMRUNTIME = '/runtime';
        m.FS.mkdirTree('/home/user');
        m.FS.writeFile('/basic.lua', lua);
      },
    ],
  });

  const args = ['nvim', '-l', '/basic.lua'];
  const argv = nvim._malloc((args.length + 1) * 4);
  for (const [i, arg] of args.entries()) {
    const size = nvim.lengthBytesUTF8(arg) + 1;
    const ptr = nvim._malloc(size);
    nvim.stringToUTF8(arg, ptr, size);
    nvim.setValue(argv + 4 * i, ptr, '*');
  }
  nvim.setValue(argv + 4 * args.length, 0, '*');
  nvim._nvim_main(args.length, argv);
}

main().then(
  () => {
    console.error('nvim_main() returned without exiting');
    process.exit(1);
  },
  (err) => {
    if (err?.name === 'ExitStatus') {
      process.exit(err.status); // Nvim called exit().
    }
    console.error(err);
    process.exit(1);
  }
);
