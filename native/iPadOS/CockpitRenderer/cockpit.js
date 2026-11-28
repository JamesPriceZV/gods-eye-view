(() => {
  'use strict';

  const cesiumVersion = '1.138.0';
  const terrainURL = 'https://terrain.reearth.land/cesium-mesh/ellipsoid/';
  const imageryURL =
    'https://services.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer';
  const eyeForwardMeters = 7;
  const eyeUpMeters = 2.6;
  const groundClearanceMeters = 12;
  const providerTimeoutMilliseconds = 15000;
  const renderedTimeoutMilliseconds = 20000;
  let initialization;
  let renderFailure;
  let poseRevision = 0;
  let renderedRevision = 0;

  async function initialize() {
    if (window.Cesium?.VERSION !== cesiumVersion) {
      throw new Error('The bundled Cockpit renderer could not load.');
    }

    window.CESIUM_BASE_URL = new URL('./cesium/', document.baseURI).href;
    // Cesium 1.138's classic distribution embeds nested blob importScripts
    // workers. Use the same distribution's on-disk ES module workers in WebKit.
    window.CESIUM_WORKERS = undefined;
    const [terrain, imagery] = await withDeadline(
      Promise.all([
        Cesium.CesiumTerrainProvider.fromUrl(terrainURL, {
          requestVertexNormals: true,
          ellipsoid: Cesium.Ellipsoid.WGS84,
        }),
        Cesium.ArcGisMapServerImageryProvider.fromUrl(imageryURL, {
          enablePickFeatures: false,
        }),
      ]),
      providerTimeoutMilliseconds,
      'Cockpit map sources did not respond.',
    ).catch(() => {
      throw new Error('Cockpit terrain or imagery is unavailable.');
    });
    if (!terrain.availability || !imagery.usingPrecachedTiles) {
      throw new Error('Cockpit map sources returned unsupported data.');
    }

    const viewport = document.getElementById('globe');
    const viewer = new Cesium.Viewer(viewport, {
      terrainProvider: terrain,
      baseLayer: new Cesium.ImageryLayer(imagery),
      animation: false,
      baseLayerPicker: false,
      fullscreenButton: false,
      geocoder: false,
      homeButton: false,
      infoBox: false,
      navigationHelpButton: false,
      sceneModePicker: false,
      selectionIndicator: false,
      timeline: false,
      scene3DOnly: true,
      showRenderLoopErrors: false,
      useDefaultRenderLoop: false,
    });
    viewer.scene.screenSpaceCameraController.enableInputs = false;
    viewer.creditDisplay.addStaticCredit(
      new Cesium.Credit(
        '<a href="https://terrain.reearth.land/">Re:Earth Terrain</a> and ' +
          '<a href="https://mapterhorn.com/attribution">Mapterhorn</a> ' +
          '(<a href="https://creativecommons.org/licenses/by/4.0/">CC BY 4.0</a>)',
        true,
      ),
    );
    viewer.creditDisplay.addStaticCredit(
      new Cesium.Credit(
        '<a href="https://www.esri.com/">Powered by Esri</a>',
        true,
      ),
    );
    viewer.scene.renderError.addEventListener((_scene, error) => {
      renderFailure = error;
    });
    let resizing = false;
    const resizeObserver = new ResizeObserver(async () => {
      const revision = poseRevision;
      if (resizing || revision === 0 || renderedRevision !== revision) return;
      resizing = true;
      try {
        await waitForRenderedTerrain(viewer, revision);
      } catch (error) {
        if (revision === poseRevision) renderFailure ??= error;
      } finally {
        resizing = false;
      }
    });
    resizeObserver.observe(viewport);
    window.addEventListener('pagehide', () => resizeObserver.disconnect(), {
      once: true,
    });
    return { viewer, terrain };
  }

  function start() {
    initialization ??= initialize();
    return initialization;
  }

  function withDeadline(operation, milliseconds, message) {
    let timer;
    const deadline = new Promise((_resolve, reject) => {
      timer = setTimeout(() => reject(new Error(message)), milliseconds);
    });
    return Promise.race([operation, deadline]).finally(() =>
      clearTimeout(timer),
    );
  }

  function requirePose(pose) {
    if (
      !pose ||
      !Number.isFinite(pose.latitude) ||
      Math.abs(pose.latitude) > 90 ||
      !Number.isFinite(pose.longitude) ||
      Math.abs(pose.longitude) > 180 ||
      !Number.isFinite(pose.heightMeters) ||
      !Number.isFinite(pose.headingDegrees) ||
      !Number.isFinite(pose.pitchDegrees) ||
      Math.abs(pose.pitchDegrees) >= 90
    ) {
      throw new Error('The Cockpit camera position is invalid.');
    }
    return pose;
  }

  function waitForRenderedTerrain(viewer, revision) {
    const { scene, camera } = viewer;

    return new Promise((resolve, reject) => {
      let frame;
      const deadline = setTimeout(() => {
        cancelAnimationFrame(frame);
        reject(
          new Error('No rendered terrain was observed in the Cockpit view.'),
        );
      }, renderedTimeoutMilliseconds);

      function render() {
        if (revision !== poseRevision) {
          clearTimeout(deadline);
          reject(
            new Error('A newer Cockpit camera position replaced this update.'),
          );
          return;
        }
        try {
          viewer.resize();
          viewer.render();
          if (renderFailure) throw renderFailure;

          const { clientWidth, clientHeight } = scene.canvas;
          if (scene.globe.tilesLoaded && clientWidth > 0 && clientHeight > 0) {
            // The lower-center ray must meet terrain currently drawn by Cesium.
            const ray = camera.getPickRay(
              new Cesium.Cartesian2(clientWidth * 0.5, clientHeight * 0.85),
            );
            const surface = ray && scene.globe.pick(ray, scene);
            if (surface) {
              clearTimeout(deadline);
              resolve(Cesium.Cartographic.fromCartesian(surface));
              return;
            }
          }
        } catch {
          clearTimeout(deadline);
          reject(new Error('Cockpit terrain could not be rendered.'));
          return;
        }
        frame = requestAnimationFrame(render);
      }

      frame = requestAnimationFrame(render);
    });
  }

  async function setPose(input) {
    const pose = requirePose(input);
    const revision = ++poseRevision;
    const { viewer, terrain } = await start();
    const pivot = Cesium.Cartographic.fromDegrees(
      pose.longitude,
      pose.latitude,
      pose.heightMeters,
    );
    const heading = Cesium.Math.toRadians(pose.headingDegrees);
    const localFrame = Cesium.Transforms.eastNorthUpToFixedFrame(
      Cesium.Cartographic.toCartesian(pivot),
    );
    const eye = Cesium.Cartographic.fromCartesian(
      Cesium.Matrix4.multiplyByPoint(
        localFrame,
        new Cesium.Cartesian3(
          Math.sin(heading) * eyeForwardMeters,
          Math.cos(heading) * eyeForwardMeters,
          eyeUpMeters,
        ),
        new Cesium.Cartesian3(),
      ),
    );

    const [pivotGround, eyeGround] = await withDeadline(
      Cesium.sampleTerrainMostDetailed(
        terrain,
        [Cesium.Cartographic.clone(pivot), Cesium.Cartographic.clone(eye)],
        true,
      ),
      providerTimeoutMilliseconds,
      'Cockpit terrain elevation did not respond.',
    ).catch(() => {
      throw new Error('The Cockpit terrain elevation is unavailable.');
    });
    if (revision !== poseRevision) {
      throw new Error('A newer Cockpit camera position replaced this update.');
    }
    if (
      !Number.isFinite(pivotGround?.height) ||
      !Number.isFinite(eyeGround?.height)
    ) {
      throw new Error('The Cockpit terrain elevation is unavailable.');
    }

    const terrainHeightMeters = Math.max(pivotGround.height, eyeGround.height);
    eye.height = Math.max(
      eye.height,
      terrainHeightMeters + groundClearanceMeters,
    );
    const { camera } = viewer;
    camera.setView({
      destination: Cesium.Cartographic.toCartesian(eye),
      orientation: {
        heading,
        pitch: Cesium.Math.toRadians(pose.pitchDegrees),
        roll: 0,
      },
    });

    const surface = await waitForRenderedTerrain(viewer, revision);
    renderedRevision = revision;
    const applied = camera.positionCartographic;
    return {
      rendered: true,
      terrainHeightMeters,
      cameraHeightMeters: applied.height,
      cameraGroundClearanceMeters: applied.height - terrainHeightMeters,
      appliedLatitude: Cesium.Math.toDegrees(applied.latitude),
      appliedLongitude: Cesium.Math.toDegrees(applied.longitude),
      appliedHeadingDegrees: Cesium.Math.toDegrees(camera.heading),
      appliedPitchDegrees: Cesium.Math.toDegrees(camera.pitch),
      visibleTerrainLatitude: Cesium.Math.toDegrees(surface.latitude),
      visibleTerrainLongitude: Cesium.Math.toDegrees(surface.longitude),
      visibleTerrainHeightMeters: surface.height,
    };
  }

  window.gevCockpit = Object.freeze({
    async ready() {
      await start();
      return { ready: true, cesiumVersion };
    },
    setPose,
  });
})();
