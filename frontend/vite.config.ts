import { defineConfig } from 'vitest/config';
import react from '@vitejs/plugin-react';

// Fixed file names: web/next/index.html is written by hand and the server adds ?v=<stamp> to every script and style.
export default defineConfig({
  plugins: [react()],
  base: '',
  publicDir: false,
  build: {
    outDir: '../web/next/app',
    emptyOutDir: true,
    assetsInlineLimit: 0, // the Content-Security-Policy of the portal does not allow data: URLs
    rollupOptions: {
      input: 'src/main.tsx',
      output: { entryFileNames: 'app.js', chunkFileNames: 'chunk-[name].js', assetFileNames: (a) => (a.names?.[0]?.endsWith('.css') ? 'app.css' : '[name][extname]') }
    }
  },
  test: { environment: 'jsdom', css: true }
});
