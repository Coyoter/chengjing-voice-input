# 第三方軟體與模型授權聲明（Third-Party Notices）

「澄境語音輸入法」（ChengjingVoice）使用以下公開授權之第三方軟體元件與於首次執行時由使用者下載之模型權重。

---

## 1. transcribe.cpp

- 來源：https://github.com/handy-computer/transcribe.cpp
- 固定版本：`fcdf11ce393741db1bf7a84c9d3b6d74c6684866`
- 授權：MIT License

```text
MIT License

Copyright (c) 2026 The transcribe.cpp authors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

---

## 2. ggml（隨 transcribe.cpp 內嵌編譯）

- 授權：MIT License

```text
MIT License

Copyright (c) 2023-2026 The ggml authors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

---

## 3. miniz（隨 transcribe.cpp 內嵌編譯）

- 授權：MIT License

```text
Copyright 2013-2014 RAD Game Tools and Valve Software
Copyright 2010-2014 Rich Geldreich and Tenacious Software LLC

All Rights Reserved.

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

---

## 4. Cohere Transcribe 2.0 Nano（使用者首次手動下載，不隨套件內附）

- 原始模型：https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano
- 量化權重：https://huggingface.co/handy-computer/cohere-transcribe-2.0-nano-gguf
- 固定 revision：`e964315c3683c5c767418452ccce0819f455ac11`
- 檔案：`cohere-transcribe-2.0-nano-Q8_0.gguf`（527,797,280 bytes，SHA-256：`2afb16bce03e75f2c25aefc3dbc0eaba8734a98a6ddb3bba50147d6b6fcbcd89`）
- 量化模型頁標示授權：Apache License 2.0（https://www.apache.org/licenses/LICENSE-2.0）
- 說明：應用程式本身不含權重檔；使用者點選「下載模型」後始自 Hugging Face 取得並於本機校驗 SHA-256 後儲存於使用者目錄下。

---

## 5. Qwen3-ASR 1.7B（選用本機模型，使用者手動下載，不隨套件內附）

- 原始模型：https://huggingface.co/Qwen/Qwen3-ASR-1.7B（Alibaba Qwen Team）
- 量化權重：https://huggingface.co/handy-computer/Qwen3-ASR-1.7B-gguf
- 固定 revision：`0e0a596e3959c3f3f2ab7d443a5b6f0f4a4bba6f`
- 檔案：`Qwen3-ASR-1.7B-Q8_0.gguf`（2,185,030,624 bytes，SHA-256：`9a0d81792dfea2d5f278b8a63deb3ea6e02139ce42c2301f32ea19c4f77526b7`）
- 授權：Apache License 2.0（https://www.apache.org/licenses/LICENSE-2.0）
- 說明：應用程式本身不含權重檔；使用者點選「Qwen3-ASR 1.7B」後始自 Hugging Face 取得並於本機校驗 SHA-256 後儲存於使用者目錄下。
