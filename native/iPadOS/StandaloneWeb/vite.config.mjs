import { fileURLToPath } from 'node:url';
import { defineConfig } from 'vite';
import { BROWSER_CSP, createBrowserViteConfig } from '../../../build/vite.js';

const root = fileURLToPath(new URL('../../../', import.meta.url));
const bootstrapName = 'standalone-cesium.js';
const browserPolicy = BROWSER_CSP.split('; ')
  .filter((directive) => !directive.startsWith('frame-ancestors '))
  .map((directive) => {
    // Knockout in the pinned, bundled Cesium needs unsafe-eval. Runtime code
    // must come from this app's resources, including in embedded frames.
    if (directive.startsWith('script-src ')) {
      return "script-src 'self' 'unsafe-eval' blob:";
    }
    if (directive.startsWith('frame-src ')) return "frame-src 'self' blob:";
    return directive;
  })
  .join('; ');

function standaloneWebBootstrap() {
  return {
    name: 'standalone-web-bootstrap',
    apply: 'build',
    generateBundle() {
      this.emitFile({
        type: 'asset',
        fileName: bootstrapName,
        source:
          "window.CESIUM_BASE_URL = '/cesium/';\n" +
          // The classic distribution's default nested blob workers are rejected
          // by WebKit. Use the module workers staged alongside that distribution.
          'window.CESIUM_WORKERS = undefined;\n',
      });
    },
    transformIndexHtml: {
      order: 'post',
      handler(html) {
        const cesium = '<script src="/cesium/Cesium.js"></script>';
        if (!html.includes(cesium)) {
          throw new Error(
            'Standalone Web cannot locate the staged Cesium entry.',
          );
        }
        return {
          html: html.replace(
            cesium,
            `${cesium}\n  <script src="/${bootstrapName}"></script>`,
          ),
          tags: [
            {
              tag: 'meta',
              attrs: {
                'http-equiv': 'Content-Security-Policy',
                content: browserPolicy,
              },
              injectTo: 'head-prepend',
            },
          ],
        };
      },
    },
  };
}

export default defineConfig({
  ...createBrowserViteConfig({
    command: 'build',
    googleApiKey: '',
    cesiumToken: '',
    mapillaryToken: '',
    plugins: [standaloneWebBootstrap()],
  }),
  root,
  base: '/',
  // This entry never imports the web server's environment, providers, or MCP.
  envDir: false,
  envPrefix: [],
});
