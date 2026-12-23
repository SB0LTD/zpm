# Third-party notices: src/image/assetcar

`deepmap.sig` (deepmap2 and legacy deepmap) and the RLE and palette-img
decoders in `bitmap.sig` are ports of algorithms from **carfile-go**
(<https://github.com/devcxm/carfile-go>, `codec/deepmap2`, `codec/deepmap`,
`codec/rle`, `codec/palette`), used under the MIT License:

```
MIT License

Copyright (c) 2026 devcxm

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

Format facts (no code) also come from Timac's "Reverse engineering the .car
file format" (blog.timac.org, 2018), dbg.re's CAR file notes, and the
class-dumped CoreUI headers published with ThemeEngine and acextract. Where
the data disagreed with those sources (attribute ids 26/27, the CSI flag
bits, the direction values, the INLK origin, MLEC v1 chunk counts), the code
follows the data and says so in its comments.
