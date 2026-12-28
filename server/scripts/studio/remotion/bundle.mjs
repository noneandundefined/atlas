import {bundle} from '@remotion/bundler';
import path from 'node:path';

await bundle({
    entryPoint: path.resolve('chart.tsx'),
    outDir: path.resolve('dist'),
    enableCaching: false,
});
