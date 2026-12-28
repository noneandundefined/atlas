import {readFileSync} from 'node:fs';
import {fileURLToPath} from 'node:url';
import {renderMedia, selectComposition} from '@remotion/renderer';
import Matter from 'matter-js';

function bakeMarker(plan) {
    // Drop the reveal marker on the baseline after the last quote.
    // Solve at 120 Hz, then sample. Concurrent workers need no shared state.
    const world = Matter.Engine.create();
    const peak = Math.max(...plan.prices);
    const last = 283 + (peak - plan.prices.at(-1)) * 239 / Math.max(1, peak - Math.min(...plan.prices));
    const ball = Matter.Bodies.circle(468, last, 14, {restitution: 0.62, frictionAir: 0.003});
    const floor = Matter.Bodies.rectangle(270, 586, 540, 20, {isStatic: true});
    Matter.Composite.add(world.world, [ball, floor]);
    const trajectory = [];
    for (let frame = plan.hits.at(-1); frame < plan.frames; frame++) {
        trajectory.push(ball.position.y);
        for (let step = 0; step < 4; step++) {
            Matter.Engine.update(world, 1000 / 120);
        }
    }
    if (trajectory.some(y => !Number.isFinite(y) || y < 240 || y > 565)) {
        throw new Error('marker left the chart');
    }
    return trajectory;
}

const plan = JSON.parse(readFileSync(0, 'utf8'));
const inputProps = {...plan, marker: bakeMarker(plan)};
const options = {
    serveUrl: fileURLToPath(new URL('./dist', import.meta.url)),
    browserExecutable: '/usr/bin/chromium-headless-shell',
    inputProps,
    onBrowserDownload: () => { throw new Error('Local browser missing'); },
};
const composition = await selectComposition({...options, id: 'AtlasChart'});
await renderMedia({
    ...options,
    composition,
    frameRange: [plan.start, plan.end - 1],
    codec: 'h264',
    imageFormat: 'png',
    colorSpace: 'bt709',
    pixelFormat: 'yuv420p',
    outputLocation: '/out/.clip.mp4',
    concurrency: 2,
    muted: true,
    isProduction: false,
});
