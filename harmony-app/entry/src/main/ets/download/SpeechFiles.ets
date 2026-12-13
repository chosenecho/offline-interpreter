import { ModelRemoteFile } from '../model/InterpreterModels';

// Raw files only. Keep lengths and digests aligned with the engine's models/manifest.json.
const MS: string = 'https://www.modelscope.cn/models/';
const MATCHA: string = MS + 'bujidc/matcha-icefall-zh-en/resolve/master/';
const MATCHA_ALT: string = MS + 'liaowenbin/matcha-icefall-zh-en/resolve/master/';
const VOICE: string = MS + 'dengcunqin/matcha_tts_zh_en_20251010/resolve/master/';

export const SPEECH_FILES: ModelRemoteFile[] = [
  {
    url: VOICE + 'model-steps-3.onnx',
    fallbackUrl: MATCHA + 'model-steps-3.onnx',
    huggingFaceUrl: 'https://huggingface.co/csukuangfj/matcha-icefall-zh-en/resolve/main/model-steps-3.onnx',
    relativePath: 'matcha-zh-en/model-steps-3.onnx', bytes: 75717082,
    sha256: '524286bf6cf11be74329ae1c682ac69e34d6860c2ea9fd1290319d561540b16a',
  },
  {
    url: VOICE + 'vocos-16khz-univ.onnx',
    fallbackUrl: MATCHA + 'vocos-16khz-univ.onnx',
    huggingFaceUrl: 'https://huggingface.co/wmghf2023/vocos-16khz-univ-mirror/resolve/main/vocos-16khz-univ.onnx',
    relativePath: 'matcha-zh-en/vocos-16khz-univ.onnx', bytes: 53882848,
    sha256: 'b599142a1fb8ff03de3e84ac35ff537c619e56f4267a6fe894851a42844acf9e',
  },
  {
    url: MATCHA + 'tokens.txt',
    fallbackUrl: MATCHA_ALT + 'tokens.txt',
    huggingFaceUrl: 'https://huggingface.co/csukuangfj/matcha-icefall-zh-en/resolve/main/tokens.txt',
    relativePath: 'matcha-zh-en/tokens.txt', bytes: 21146,
    sha256: '77fee8e5e5dd96b3547119e6159292c648e99e065c54c97777722e3ce710b9a4',
  },
  {
    url: MATCHA + 'lexicon.txt',
    fallbackUrl: MATCHA_ALT + 'lexicon.txt',
    huggingFaceUrl: 'https://huggingface.co/csukuangfj/matcha-icefall-zh-en/resolve/main/lexicon.txt',
    relativePath: 'matcha-zh-en/lexicon.txt', bytes: 1400278,
    sha256: '599efdcdaff4df2a123ce988c2cb90abcd59b919ef609ce36eb587d68b7ca2c0',
  },
  {
    url: MS + 'liaowenbin/kokoro-int8-multi-lang-v1_1/resolve/master/' + 'lexicon-us-en.txt',
    fallbackUrl: MS + 'finchxu/kokoro-multi-lang-v1_1/resolve/master/' + 'lexicon-us-en.txt',
    huggingFaceUrl: 'https://huggingface.co/csukuangfj/kokoro-int8-multi-lang-v1_1/resolve/main/lexicon-us-en.txt',
    relativePath: 'matcha-zh-en/lexicon-us-en.txt', bytes: 5956885,
    sha256: '7daaab53a181be9885b853a8582bf1838186317e5dadacbcef9c426d6fa0da14',
  },
];
