import React from 'react';
import {AbsoluteFill, Composition, registerRoot, useCurrentFrame} from 'remotion';

type Props = {
    width: number;
    frames: number;
    prices: number[];
    hits: number[];
    marker: number[];
    cut: number;
    reveal: number;
    ledger: boolean;
};

const Chart: React.FC<Props> = ({prices, hits, marker, cut, reveal, ledger}) => {
    const frame = useCurrentFrame();
    const open = frame >= reveal;
    const values = open ? prices : prices.slice(0, cut);
    const max = Math.max(...values);
    const range = Math.max(1, max - Math.min(...values));
    const x = (n: number) => 56 + n * 412 / (prices.length - 1);
    const y = (v: number) => 283 + (max - v) * 239 / range;
    const line = values.map((value, i) => [x(i), y(value)].join(',')).join(' ');
    const committed = Math.max(0, values.filter((_, n) => hits[n] <= frame).length - 1);
    const next = Math.min(committed + 1, values.length - 1);
    const fraction = Math.max(0, (frame - hits[committed]) / Math.max(1, hits[next] - hits[committed]));
    const position = x(committed) + fraction * (x(next) - x(committed));
    const done = frame >= hits[hits.length - 1];
    const offset = frame - hits[hits.length - 1];
    const rise = done ? values[values.length - 1] - values[cut - 1] : 0;
    const result = done ? (rise > 0 ? '+' : '') + String(rise).replace('-', '−') : '';
    const title = done ? 'Участок открыт' : 'Что будет дальше?';
    const subtitle = done ? 'Изменение за скрытый участок'
        : open ? 'Открываем продолжение' : 'Выберите направление';
    return (
        <AbsoluteFill style={{backgroundColor: '#0B1B26', fontFamily: 'DejaVu Sans'}}>
            <svg viewBox="0 0 540 960" width="100%" height="100%"
                 textAnchor="middle" fill="#F9F4E7" fontWeight={700}>
                <defs>
                    <clipPath id="window">
                        <rect x={50} y={245} width={position - 47} height={319}/>
                    </clipPath>
                </defs>
                <text x={270} y={83} fontSize={16} fill="#EAC16B">
                    {ledger ? 'УЧЕБНЫЙ БАЛАНС  /  ₽' : 'УЧЕБНЫЙ РЯД  /  ПУНКТЫ'}
                </text>
                <text x={270} y={161} fontSize={36}>{title}</text>
                <rect x={30} y={225} width={480} height={385} rx={22} fill="#15374B"/>
                {[0, 1, 2, 3, 4].map(n =>
                    <line key={n} x1={50} x2={490} y1={280 + n*60} y2={280 + n*60} stroke="#336273"/>
                )}
                <polyline points={line} clipPath="url(#window)" fill="none" stroke="#61EBC3"
                          strokeWidth={6} strokeLinejoin="round"/>
                <line x1={position} x2={position} y1={241} y2={553} stroke="#F0DB93" strokeWidth={2}/>
                {!open && <text x={(468+x(cut-1))/2} y={408} fontSize={34} fill="#F0DB93">?</text>}
                <line x1={50} x2={490} y1={576} y2={576} stroke="#336273"/>
                {done && <circle cx={468} cy={marker[offset]} r={14} fill="#FFD47A"/>}
                <text x={270} y={695} fontSize={24}>{subtitle}</text>
                {done && <text x={270} y={774} fontSize={47} fill="#FFD47A">{result}</text>}
            </svg>
        </AbsoluteFill>
    );
};

const Root: React.FC = () => (
    <Composition id="AtlasChart" component={Chart} fps={30} width={540} height={960}
                 durationInFrames={480}
                 defaultProps={{width: 540, frames: 480, prices: [1, 2, 1], cut: 2, reveal: 300,
                                hits: [12, 240, 300], marker: [], ledger: false}}
                 calculateMetadata={({props}) => ({
                     width: props.width, height: props.width*16/9, durationInFrames: props.frames,
                 })}/>
);

registerRoot(Root);
