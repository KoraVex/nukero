/* Nukero site effects: the hanko seal, the tunnel demo and the live panels.
 *
 * Burst, shards, puffs, slash and lettering follow the app's SakugaFXEngine.swift, which is ported in
 * part from finktheartist/sakuga-vfx (https://github.com/finktheartist/sakuga-vfx):
 *
 * MIT License
 *
 * Copyright (c) 2026 Justin Finkelman
 *
 * Permission is hereby granted, free of charge, to any person obtaining a copy
 * of this software and associated documentation files (the "Software"), to deal
 * in the Software without restriction, including without limitation the rights
 * to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
 * copies of the Software, and to permit persons to whom the Software is
 * furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in all
 * copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 * OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
 * SOFTWARE.
 */
(() => {
  "use strict";
  const $ = id => document.getElementById(id);
  const calm = matchMedia("(prefers-reduced-motion: reduce)");
  const TAU = Math.PI * 2;
  const rnd = (a, b) => b === undefined ? Math.random() * a : a + Math.random() * (b - a);
  const clamp = (v, a = 0, b = 1) => Math.min(b, Math.max(a, v));
  const easeOut = k => 1 - (1 - k) ** 3;
  const easeIn = k => k ** 3;
  const easeBack = k => 1 + 2.7 * (k - 1) ** 3 + 1.7 * (k - 1) ** 2;
  document.documentElement.classList.add("js");

  // ---- Effects canvas: fixed over the viewport, particles live in page coordinates ----
  const DAY = {fill: "#FFFFFF", shade: "#B8B3FF", line: "#5A4FD8", accent: "#FF5FA8", ink: "#1D1A4A", edge: "#FFFFFF"};
  const NIGHT = {fill: "#1D1A3C", shade: "#4A409E", line: "#9A92FF", accent: "#FF5FA8", ink: "#F2F0FF", edge: "#1D1A3C"};
  const WORDS = {
    don: [520, 297, "M3 290C4 287 6 283 7 281C9 277 18 252 19 248C20 246 19 246 15 250C13 253 11 255 11 254C12 253 15 242 19 230C24 218 30 195 34 180C38 165 43 144 46 133C49 122 51 113 51 113C50 113 50 110 51 107C52 104 52 98 52 94C53 86 57 69 63 54C69 41 69 40 70 41C71 42 72 42 74 40L76 38L75 40C75 43 76 42 85 34C90 28 94 24 95 24C95 24 94 27 92 30C87 40 88 40 100 28C106 22 111 18 111 18C111 18 110 20 109 22C107 28 108 28 114 23C123 15 124 15 122 19C120 21 120 22 121 21C124 20 132 14 136 10C141 5 141 5 136 14C132 23 132 23 135 23C136 22 136 22 135 24C133 29 131 36 132 36C132 36 133 35 135 34C136 32 138 31 138 31C138 31 136 39 132 48C123 71 97 147 98 148C98 148 101 147 105 145C108 144 116 141 122 138C128 136 141 131 150 128C179 117 232 98 234 98C235 98 233 101 229 104C226 108 223 111 223 111C224 111 222 114 219 117C213 124 213 124 216 123C218 123 218 124 214 128C209 133 205 139 204 142C203 143 203 143 205 142C208 140 208 141 204 147C201 150 200 152 201 152C204 151 203 152 197 159C193 163 192 166 194 166C196 166 192 169 182 173C176 175 172 177 170 176C169 176 166 177 163 178C157 180 144 185 143 185C143 185 143 184 144 184C144 183 144 183 143 183C142 183 137 185 132 186C122 189 99 198 90 201L85 204L80 216C73 232 61 258 59 261C57 263 57 263 58 258L58 252L55 255C54 256 52 259 51 260C50 261 49 262 50 261C51 258 48 261 43 267C37 274 36 274 39 268C40 265 41 262 41 262C41 261 36 266 29 273C23 280 18 285 17 285C17 284 18 282 19 279C23 271 22 272 14 281C10 286 5 291 4 292L1 296L3 290ZM223 274C222 274 221 273 220 273C219 273 218 272 218 271C218 266 214 260 212 260C211 261 210 260 210 258C208 251 208 247 208 247C208 246 208 246 207 246C207 246 206 243 207 239C207 234 207 232 206 232C205 233 205 232 206 227C207 225 210 222 214 218C222 213 223 212 220 217C218 221 220 220 233 211C244 203 247 201 243 205C242 207 241 208 241 208C242 210 296 172 333 144C343 137 352 131 353 130C356 129 382 110 397 98C403 94 408 90 408 90C408 91 403 99 397 107C393 112 393 116 396 111C397 111 398 110 398 110C398 111 394 116 390 122C379 135 379 136 382 134C384 133 384 133 383 134C379 140 373 148 372 149C371 151 371 151 381 143C385 140 388 138 389 138C389 138 386 142 382 147C378 151 375 155 375 156C377 158 353 182 344 189C342 191 332 199 323 206C304 222 280 241 277 242C276 242 273 244 269 247C259 255 226 276 225 276C225 276 224 275 223 274ZM373 264C372 264 372 263 372 262C372 261 371 259 370 259C369 257 369 257 370 252C373 244 372 243 370 246C366 249 366 248 369 243C373 237 378 226 378 225C378 222 386 217 398 211C411 204 415 202 413 204C412 205 412 206 412 207C413 207 429 203 432 202C434 201 435 200 429 212C425 222 425 222 432 217C436 214 436 214 428 226C424 231 420 238 418 242L414 249L403 255C397 258 391 261 389 263C384 266 384 266 385 263C385 261 383 261 378 264C375 265 374 265 373 264ZM392 199C392 196 438 54 441 46C444 41 453 28 458 23C463 18 463 18 462 21C461 23 460 25 459 27L458 29L461 27C462 26 467 22 470 19C477 13 477 13 473 21C471 24 470 27 470 27C471 27 476 24 483 20C496 12 497 11 495 14C491 17 494 16 505 9C512 5 517 2 517 2C518 2 515 6 512 10C507 17 500 29 502 29C502 29 504 28 506 26C509 25 511 23 512 23C514 22 514 21 507 32C499 44 497 49 502 44C505 41 504 44 498 55C488 70 483 79 477 92C473 98 470 103 470 104C467 107 455 132 456 131C460 128 459 131 450 145C446 153 438 166 434 174C425 190 425 191 426 184L426 179L420 184C416 188 412 191 411 193C409 196 408 194 410 189C411 185 410 185 405 191C403 193 401 195 401 194C402 191 401 192 396 196C394 199 392 200 392 199ZM226 147C228 140 228 140 226 141C225 141 225 140 227 136C232 128 235 122 234 121C234 120 235 118 237 115C245 103 245 103 242 104C241 105 241 104 244 102C250 96 260 88 264 87C268 86 282 87 281 88C281 89 283 89 285 89C287 89 289 90 289 90C289 91 294 92 299 94C304 95 309 96 309 97C310 98 319 102 325 102C331 103 331 103 326 108C325 110 323 113 323 113C323 114 320 118 316 121C312 125 309 129 309 129C310 129 307 132 304 136L299 142L290 142C279 141 265 142 245 148C235 150 226 152 225 153L223 153L226 147ZM133 121C133 103 157 28 160 39C160 41 161 41 166 35C173 28 174 28 173 32C171 36 172 36 180 32C184 30 188 28 188 29C189 29 192 28 195 26C201 22 202 22 199 29C197 31 196 36 195 39C192 46 167 99 165 101C164 102 164 102 164 100C164 99 163 100 158 104C153 109 153 109 153 107L153 104L149 107C147 108 143 112 139 116C136 120 133 122 133 121ZM180 104C180 97 192 64 203 43C210 29 220 16 218 22L218 25L225 21C231 16 233 15 231 18C226 25 230 23 245 13C251 10 255 7 255 8C255 8 253 12 251 15C246 22 245 25 248 22C251 20 250 22 246 30C241 38 240 39 243 38C245 37 245 36 228 62C212 85 208 91 209 87C209 85 208 84 207 86C206 86 204 88 202 90L198 93L199 90C200 87 198 88 188 98C184 102 180 105 180 104Z"],
    shu: [520, 266, "M8 258C11 255 14 252 14 251C14 251 15 250 16 249C17 248 19 244 19 242C19 242 20 241 20 240C22 237 22 236 19 238C16 239 16 238 21 234C25 231 26 229 26 227C26 226 27 225 27 224C28 223 29 222 28 222C28 221 60 197 61 198C62 198 86 181 120 157C144 140 146 138 171 118C216 81 246 58 270 42C277 37 277 37 256 58C235 78 217 98 182 138C139 187 131 194 76 230C56 242 57 242 63 236C66 233 68 230 68 230C67 230 67 230 51 240C45 244 38 249 36 250L32 252L36 247L42 242L37 245C35 246 31 249 28 250C24 253 22 254 24 252C24 251 24 251 23 252C22 252 17 255 12 258L2 264L8 258ZM24 221C28 216 42 207 40 209C38 212 30 218 24 221L20 223L24 221ZM192 189C192 188 194 187 197 185C202 182 203 180 200 181C199 182 202 179 206 175C210 171 213 168 212 168C211 168 211 168 212 166C216 161 216 160 213 161C211 162 209 162 209 162C209 161 217 156 218 156C218 156 220 155 222 153C227 149 250 140 277 132C287 129 290 128 291 127C291 125 294 118 298 109C301 101 304 94 304 93C304 93 291 99 276 106C261 113 247 119 244 120L240 122L242 120C243 118 244 117 244 116C244 116 245 115 246 114C246 113 247 112 247 111C246 111 247 109 247 108C249 106 248 103 246 103C245 104 246 102 248 100C253 94 253 94 249 94C247 95 245 95 245 95C245 94 257 88 258 88C258 89 262 87 266 86C282 78 340 57 341 58C341 59 340 60 338 62C335 67 336 67 344 64C347 63 349 62 350 62C350 62 346 68 342 74C333 88 313 122 314 123C314 123 325 121 336 118C361 111 367 110 366 111C366 112 365 112 364 112C363 112 363 112 364 113C365 114 366 115 365 115C365 116 368 116 373 116L380 115L376 117C373 118 360 123 348 127C336 132 323 136 321 138C319 139 300 146 280 154C259 162 233 172 222 177C192 189 192 189 192 189ZM38 158C43 153 46 150 46 150C45 150 46 148 46 146C47 145 47 143 47 143C46 143 46 142 47 141C48 139 48 139 47 139C45 140 45 139 47 137L49 133L44 136L40 138L46 132C54 124 55 120 48 124C43 127 42 127 46 122C53 115 77 103 108 91C123 85 138 79 150 73C156 71 163 68 166 68C168 67 172 66 174 65C180 62 180 63 172 69C164 76 160 80 164 79C165 78 164 79 162 81C161 82 160 84 160 84C159 85 155 89 149 93C138 100 132 105 135 103C145 98 108 124 82 139C63 150 61 151 66 147C71 143 68 144 56 151C50 155 45 158 44 158C43 158 40 159 36 161L30 165L38 158ZM379 158C380 157 386 149 392 141C411 116 432 84 453 48C463 32 471 22 472 22C472 23 475 22 477 20C480 18 482 17 483 17C483 17 487 15 492 13C497 11 501 9 502 9C503 10 513 5 516 3C526-6 468 68 451 84C441 95 413 124 392 146C384 154 378 160 379 158ZM380 93C380 90 380 81 380 73C381 55 384 41 386 45C386 46 388 45 390 43C392 41 393 40 393 41C393 41 394 41 395 40C396 39 398 38 399 37C400 37 403 36 405 34C407 33 409 32 410 32C410 32 412 30 415 28C417 26 419 25 419 25C419 29 398 75 395 78C394 79 392 82 390 84C388 86 386 89 385 90C384 91 383 93 382 95C379 99 379 99 380 93ZM46 88C57 78 59 76 62 73C63 71 66 69 67 68C69 66 69 66 66 68C62 69 61 69 64 67C66 65 67 62 65 63C63 65 64 62 67 58L70 53L67 54C65 54 62 55 61 55C60 56 61 54 65 52C69 50 72 47 74 46C80 40 154 13 159 15C160 15 160 15 160 14C159 13 159 13 160 14C161 14 167 12 174 9C186 5 189 4 184 7C174 14 168 21 172 21C173 21 171 24 167 28C164 32 162 34 164 34C168 32 160 38 147 45C140 49 132 54 128 57C124 59 115 64 107 69C99 73 90 78 86 80C82 82 80 82 81 82C81 81 82 80 82 80C82 80 83 79 84 78C85 76 82 77 73 82C66 86 60 89 60 89C59 89 60 88 64 81C65 79 64 80 58 82C55 85 49 87 47 89L42 91L46 88ZM412 83C412 82 416 59 418 50C420 41 425 30 426 31C426 32 432 28 433 26C434 25 439 23 451 17C453 16 456 14 457 13C461 10 461 10 448 35C434 60 433 61 425 69C421 73 416 78 415 80C413 84 412 85 412 83Z"],
    kachi: [520, 295, "M28 292C28 290 53 225 68 186C72 175 75 167 75 167C73 167 30 186 15 193C8 196 2 199 1 199C1 198 25 138 26 137C26 136 41 132 59 127C76 122 91 118 92 118C92 117 97 103 102 85C108 68 113 53 114 53C114 52 118 51 122 51C126 50 138 48 147 46C157 45 166 43 166 44C168 45 167 49 156 74C149 89 144 101 144 102C144 103 171 94 195 86C218 78 216 78 220 84C221 87 224 92 227 96L231 102L221 122C208 150 203 160 188 196C163 260 160 265 148 265C143 265 139 262 125 247C114 235 111 231 102 228C97 226 97 226 111 223C117 223 125 221 130 220L139 218L141 213C143 208 168 136 168 135C167 135 157 138 145 142L124 149L108 180C90 219 84 232 82 236C80 241 79 243 73 246C70 248 60 259 49 270C26 295 28 294 28 292ZM258 263C258 261 271 217 281 187C287 168 292 152 292 151C291 151 235 175 220 183C214 186 210 188 209 188C209 187 217 151 219 145C220 142 221 142 262 126C285 117 304 110 304 110C304 109 310 81 310 80C309 80 289 89 263 101C252 106 244 110 243 110C243 109 245 106 247 102C252 92 252 92 245 92C242 92 239 92 239 92C240 88 378 1 383 1C384 1 383 3 382 5C379 10 379 11 384 15C387 17 387 18 387 20C386 25 388 28 395 35L402 42L399 43C396 44 358 60 357 60C357 61 347 94 347 95C347 96 359 92 373 87C403 77 428 69 429 69C429 69 425 75 419 82C413 89 406 98 403 101C398 109 401 108 362 124C348 129 336 134 336 134C336 135 333 141 330 150C307 205 308 203 301 210C297 214 292 221 288 226C273 245 258 264 258 263ZM427 204C427 199 485 90 490 84C491 84 494 84 500 85C505 86 512 87 514 87C517 88 519 89 520 90C520 90 510 105 497 124L475 156L451 180C438 194 427 204 427 204ZM406 136C407 124 408 114 408 113C409 112 433 98 435 98C436 98 437 96 432 121L427 143L417 150C412 155 407 158 406 158C406 158 406 148 406 136ZM439 135C440 124 445 90 445 89C447 88 469 80 470 81C470 81 468 91 465 103L460 124L450 134C445 139 440 143 440 143C439 143 439 140 439 135Z"],
    zubaan: [520, 237, "M12 224C13 223 16 218 19 213C25 203 26 200 24 203C21 206 21 204 25 199C27 196 31 190 33 186C35 181 39 175 41 172C43 168 46 164 47 163C48 161 48 160 49 161C49 162 50 161 51 159C52 158 53 157 53 156C52 156 52 156 52 157C52 157 52 158 51 158C50 158 55 149 63 136C66 132 70 126 72 124C73 121 80 110 87 100C101 78 101 79 97 81C82 88 61 102 52 111C43 119 41 119 31 116C24 114 12 102 13 100C14 99 14 98 14 97C12 96 16 91 19 89C21 89 24 86 26 85C31 81 33 81 30 85C29 86 28 87 28 88C29 88 38 84 56 76C65 72 80 65 90 61C105 54 109 52 113 49C118 43 122 42 126 45C127 46 130 48 133 49C137 51 146 65 145 70C144 73 138 79 132 83C129 85 123 92 119 98C112 106 100 122 93 129C92 131 94 132 107 141C144 165 145 167 146 180C146 191 142 195 134 195C127 195 124 193 103 168C97 161 89 152 87 150L82 144L79 148C78 149 74 155 69 161C65 167 61 173 60 174C59 175 57 177 56 178C56 180 54 181 54 180C54 180 53 180 52 181C52 182 52 182 53 182C55 180 54 183 51 186C49 188 49 188 50 186C52 183 52 182 51 182C49 184 50 182 53 178C55 175 57 173 57 174C58 174 58 174 58 173C57 173 58 171 59 169C61 165 62 164 62 164C61 164 50 179 45 187C44 189 40 193 37 197C34 200 30 204 28 206C26 209 24 211 22 213C21 214 19 217 17 220C13 225 10 228 12 224ZM153 206C155 196 155 194 154 196C150 203 157 162 163 135C168 114 169 106 168 100C167 97 167 97 169 96C171 96 172 95 172 95C172 93 178 94 181 96C183 98 186 100 188 102C194 105 196 110 194 115C190 130 180 155 179 155C177 154 175 160 177 161C178 162 178 162 177 162C176 162 175 163 174 166C173 168 171 173 170 176C168 180 166 185 165 187C164 189 163 190 163 190C163 189 162 191 161 193C160 198 154 210 153 210C153 210 153 208 153 206ZM407 203C405 201 403 199 403 198C403 197 403 197 402 198C400 200 400 200 399 198C399 196 397 195 396 195C393 195 393 195 399 183C407 167 407 167 412 169C422 173 423 178 419 192C415 207 414 208 407 203ZM267 203C267 203 268 197 269 192C273 178 277 141 276 139C275 139 273 140 271 141C264 145 257 143 251 137C247 132 247 130 253 128C255 127 261 125 265 124C274 120 298 113 300 113C301 113 303 112 304 111C308 106 325 114 325 121C325 123 307 140 300 145C295 149 293 151 293 152C293 160 284 185 282 183C282 183 282 183 282 184C283 184 283 185 282 185C282 185 281 186 280 187C280 188 279 189 278 189C278 189 275 192 273 197C269 204 267 206 267 203ZM441 203C439 203 438 201 430 195L428 193L431 186C437 174 439 171 440 172C441 173 442 173 442 172C443 171 449 174 453 177C457 180 457 182 453 192C449 202 445 205 441 203ZM242 194C239 189 235 180 233 174C229 162 228 162 231 174C236 189 234 187 228 171C223 155 217 139 215 132C205 107 202 88 208 89C210 89 210 88 210 86C210 84 210 83 211 83C211 83 212 82 213 81C214 78 214 78 218 79C223 79 224 81 230 103C243 147 255 198 249 183C247 180 247 181 247 190C248 196 248 201 248 202C249 202 249 203 248 203C248 203 245 199 242 194ZM43 195C43 195 44 193 45 192C46 191 47 189 46 188C46 188 47 186 48 185C50 183 50 183 49 185C48 186 48 187 48 188C48 189 44 196 43 196C43 196 43 196 43 195ZM334 190C332 189 330 187 329 186C328 185 326 182 324 180C319 175 319 170 324 158C327 152 329 151 329 155C329 164 332 162 353 138C359 132 370 120 378 111C387 102 395 93 396 91C398 89 399 88 400 88C401 89 419 69 423 63C424 62 425 62 426 62C426 63 423 68 419 74C415 80 411 86 410 88C408 91 406 95 404 98C402 102 401 103 402 102C407 96 413 90 413 91C413 92 409 99 403 107C398 115 392 123 391 125C391 127 388 131 386 133C385 136 381 142 378 147C375 152 370 160 366 164C362 169 357 177 355 181C349 192 341 196 334 190ZM452 162C452 159 452 159 450 160C448 162 449 160 453 148C461 125 465 112 465 111C464 111 463 114 461 119C453 139 446 155 451 140C451 139 454 131 457 124C463 105 484 53 485 52C486 51 488 51 489 51C491 52 492 51 493 50C495 48 498 49 499 52C500 54 501 55 503 54C506 54 508 56 508 62C508 65 505 71 496 92C489 106 483 118 483 119C483 120 466 154 465 154C464 154 466 147 468 144C470 140 473 132 472 132C472 132 470 137 467 142C464 148 460 154 458 157C456 159 454 162 453 163C452 164 452 164 452 162ZM419 158C418 151 421 139 425 124C430 108 431 105 430 106C430 106 428 110 426 115C425 120 423 126 421 129C420 132 419 134 419 135C419 135 419 136 418 137C417 137 417 136 417 134C420 124 449 35 451 30C452 28 457 27 457 29C457 30 458 29 460 27C464 23 466 24 467 29C468 32 469 32 472 32C479 31 478 40 467 65C462 75 458 87 456 92C454 96 452 102 451 105C449 108 446 115 444 120C442 126 439 132 437 134C436 135 435 137 435 138C435 138 434 139 433 139C433 140 431 142 430 143C429 146 428 147 428 146C427 145 427 145 428 147C428 148 428 149 427 149C427 148 425 151 423 154C420 161 419 162 419 158ZM295 135C297 131 299 128 299 127C298 127 279 136 279 137C279 138 280 138 281 138C283 138 289 141 291 142C291 142 293 139 295 135ZM361 106C359 105 355 103 354 102C351 101 347 100 349 102C353 105 346 103 339 99C322 90 315 84 318 79C318 78 319 75 319 72C319 69 319 68 321 67C322 67 323 66 323 65C323 64 323 64 324 64C329 64 334 65 335 66C339 68 357 88 356 89C356 89 357 92 361 98C369 109 369 109 361 106ZM238 101C233 95 231 83 231 66C232 53 231 53 241 57C249 60 251 63 251 70C250 73 250 80 249 85C248 93 248 95 245 99C242 104 241 104 238 101ZM260 101C259 100 259 97 259 96C259 94 258 93 257 92C255 91 254 84 254 64L254 51L258 51C261 50 264 51 268 53C275 56 276 57 275 66C273 77 268 99 267 96C267 93 265 94 263 99C262 103 261 104 260 101ZM400 90C400 88 397 91 395 95L393 98L396 94C398 92 400 90 400 90ZM156 82C155 80 154 80 154 81C154 84 152 83 151 79C148 73 145 59 144 49C143 44 142 37 142 33C141 27 141 25 142 24C142 23 143 21 143 20C143 17 144 15 146 17C147 17 148 17 149 17C150 17 151 18 151 19C152 20 155 22 158 23C165 26 165 25 165 55C165 76 164 77 163 79C162 79 161 81 161 82C160 85 159 85 156 82ZM179 76C179 73 178 69 177 65C176 58 175 57 175 63C175 65 175 67 175 67C172 67 169 17 172 14C173 14 174 13 175 12C177 10 182 12 188 15C193 18 193 18 193 22C193 30 191 49 190 50C189 52 188 55 188 57C187 63 186 65 185 65C185 64 184 67 183 70C181 79 180 80 179 76Z"],
    shakin: [520, 225, "M186 202C182 196 177 184 174 175C171 166 169 158 168 158C167 157 159 165 155 169C152 173 150 173 140 168C132 164 131 164 131 161C130 156 130 155 133 155C136 155 153 145 162 138C163 137 161 132 156 118C152 109 153 107 160 105C171 102 174 105 176 117C177 121 178 125 179 126C179 128 181 127 189 122C195 119 200 116 201 116C203 115 204 114 205 112C207 107 208 107 216 111C230 118 230 118 212 144C207 150 203 155 203 155C203 155 202 155 201 155C199 156 188 167 188 169C190 173 194 191 195 194C196 199 196 200 194 198C191 196 191 199 193 211C193 217 191 214 186 202ZM73 208C70 208 67 206 64 204C62 203 57 200 55 199C47 197 45 194 47 191C48 190 49 188 49 185C50 182 50 181 52 181C60 180 63 178 74 163C83 151 110 116 122 102C126 98 135 87 142 78C155 63 163 54 156 63C154 65 153 67 153 67C153 69 155 67 161 61C174 45 202 18 193 29C191 32 177 52 176 54C175 55 176 55 177 54C179 51 180 53 177 55C176 56 176 57 177 57C179 55 178 58 171 69C167 75 162 82 161 84C160 87 157 92 153 97C150 102 145 110 141 116C137 123 129 136 122 146C105 172 99 183 94 195C88 208 85 210 73 208ZM316 199C314 197 313 195 313 196C313 197 312 196 310 194C309 192 308 190 307 190C306 190 300 179 296 166C293 159 289 147 286 140L281 126L278 128C276 129 270 133 264 138C251 147 249 148 245 147C243 147 240 147 238 146C229 146 226 144 225 138C225 134 225 134 230 130C233 129 238 125 241 123C244 121 252 116 260 112C267 108 273 104 273 104C273 103 268 86 267 85C267 85 265 86 263 88C258 92 246 98 243 98C239 98 228 94 225 91C224 89 222 88 221 88C220 88 220 87 220 86C221 85 221 84 220 83C218 81 220 80 241 69C251 64 260 60 260 60C260 58 252 37 249 32C246 26 245 24 248 22C249 21 248 16 246 16C243 16 246 13 249 12C256 11 257 11 262 14C264 15 268 16 269 17C276 18 284 34 284 46C284 50 284 50 296 45C311 40 328 40 328 45C328 46 328 47 327 47C326 47 326 48 326 49C327 51 318 57 300 66C295 69 290 71 290 71C290 72 292 83 294 89L295 93L306 87C312 84 317 82 317 82C319 82 318 84 314 86C312 87 310 89 310 89C311 89 321 85 324 83C327 82 344 76 346 76C348 76 347 77 344 80C342 81 339 83 337 85C336 86 333 88 331 90C328 92 327 93 328 93C330 93 330 94 328 96C326 98 309 109 304 111C302 112 301 114 303 120C304 122 307 130 309 137C311 144 313 155 315 160C320 176 320 181 315 168C311 160 311 162 315 172C316 177 317 182 318 186C318 190 318 196 318 199C319 205 318 205 316 199ZM443 193C442 192 440 192 440 193C438 193 436 192 431 189C430 189 430 182 431 182C432 182 432 182 431 181C431 180 431 179 432 178C433 176 434 173 435 170C438 164 440 161 442 161C444 161 445 160 446 160C451 154 459 162 458 172C456 187 450 196 443 193ZM373 183C372 183 369 181 365 178C362 176 359 174 358 173C354 172 352 168 352 164C352 160 354 151 355 150C355 150 356 149 356 148C357 145 359 146 360 150C362 154 361 155 378 135C384 128 392 119 395 116C410 99 425 81 430 73C432 71 432 70 433 71C433 72 435 70 437 66C439 63 441 61 442 61C442 62 445 58 449 53C458 39 459 39 452 54C449 59 447 64 448 64C448 65 446 68 443 73C440 78 438 81 438 82C439 82 441 79 443 75C451 62 451 65 444 78C441 83 439 88 439 88C439 89 435 97 429 106C424 115 418 126 415 130C410 139 404 149 396 160C392 165 388 171 386 175C383 183 379 186 373 183ZM194 148C197 141 199 135 199 134C198 134 195 136 190 139L182 145L184 152C187 168 187 168 194 148ZM451 145C451 140 452 135 452 133C453 129 452 129 451 134C450 136 449 137 448 137C446 135 458 84 474 35C476 30 477 24 477 23C477 20 480 17 484 17C487 16 490 15 491 15C492 14 494 14 495 15C496 15 498 16 501 16C510 18 510 23 501 44C495 60 486 83 479 103C473 118 462 141 461 141C460 140 460 140 460 139C460 136 458 139 455 146C453 151 451 154 450 154C450 154 450 150 451 145ZM44 135C40 135 28 130 27 128C26 127 25 126 26 124C27 123 27 121 27 120C28 116 85 85 89 86C90 87 93 86 96 85C104 82 106 82 106 83C106 84 106 85 107 86C110 88 106 93 82 111C73 118 63 125 61 128C53 135 51 136 44 135ZM30 96C29 95 27 94 25 93C24 92 22 91 20 91C15 89 10 80 14 77C15 76 15 74 15 73C15 72 17 71 21 70C24 69 28 68 30 67C34 65 41 62 59 55C70 50 89 45 91 45C91 46 94 45 96 45C101 43 114 42 114 43C114 43 110 46 105 49C100 51 96 54 96 55C96 55 93 57 90 59C82 64 81 65 86 63C93 61 91 62 78 71C70 75 59 83 51 87C38 96 34 98 30 96ZM400 88C399 88 396 87 391 87C390 86 389 86 388 86C387 84 386 85 387 86C390 90 381 87 361 78C347 72 345 70 344 66C343 62 343 61 347 61L349 61L347 59C344 55 345 51 349 52C352 52 352 52 351 51C349 49 348 47 350 47C351 47 352 46 353 46C356 42 361 44 373 55C390 70 392 73 393 75C393 77 394 80 397 83C399 85 401 88 401 88C401 89 401 89 400 88Z"],
    pon: [520, 297, "M323 296C302 290 292 271 300 254C305 244 313 239 330 234C383 222 420 197 456 149C473 126 477 123 490 123C502 123 515 131 518 142C527 165 495 216 452 248C410 280 348 303 323 296ZM154 295C141 292 137 288 134 273C132 265 125 222 120 190C116 160 116 163 113 164C112 164 99 168 85 172C41 186 32 187 19 183C4 179-3 162 2 147C10 127 29 118 84 107C96 104 107 102 107 101C107 101 106 98 105 94C99 74 97 61 101 53C107 40 128 29 147 29C169 29 177 40 177 73C177 83 177 88 178 88C179 88 185 86 193 84L207 81L204 76C191 56 197 29 217 14C242-4 271-4 289 15C314 42 302 84 266 96L260 98L260 105C259 125 245 133 191 145C180 148 180 147 182 159C186 175 192 223 194 242C197 276 193 286 175 293C169 295 157 296 154 295ZM42 292C26 286 21 269 27 246C35 221 50 196 62 189C69 185 86 185 93 189C109 197 110 213 97 249C85 281 74 292 55 293C48 293 44 293 42 292ZM240 251C227 246 218 234 203 204C192 183 192 175 203 165C220 149 242 154 266 178C284 196 288 209 282 227C276 243 253 256 240 251ZM366 172C350 167 309 151 303 147C289 136 289 116 303 100C316 85 333 83 360 94C389 106 404 122 404 138C404 160 386 177 366 172ZM256 63C268 57 270 40 258 34C244 26 226 43 234 56C238 64 248 67 256 63Z"]
  };
  for (const k in WORDS) WORDS[k][2] = new Path2D(WORDS[k][2]);

  const cv = $("fx"), g = cv.getContext("2d");
  let parts = [], raf = 0, last = 0;
  function frame(now) {
    const dt = Math.min((now - last) / 1000, .034);
    last = now;
    const dpr = Math.min(devicePixelRatio || 1, 2), w = innerWidth, h = innerHeight;
    if (cv.width !== Math.round(w * dpr) || cv.height !== Math.round(h * dpr)) {
      cv.width = Math.round(w * dpr); cv.height = Math.round(h * dpr);
    }
    g.setTransform(1, 0, 0, 1, 0, 0);
    g.clearRect(0, 0, cv.width, cv.height);
    for (const p of parts) {
      p.t += dt;
      if (p.t < 0 || p.t >= p.life) continue;
      g.setTransform(dpr, 0, 0, dpr, -scrollX * dpr, -scrollY * dpr);
      g.lineJoin = g.lineCap = "round";
      p.draw(clamp(p.t / p.life), p.t, dt);
    }
    parts = parts.filter(p => p.t < p.life);
    raf = parts.length ? requestAnimationFrame(frame) : 0;
    if (!raf) g.clearRect(-1e5, -1e5, 2e5, 2e5);
  }
  function add(life, draw, delay = 0) {
    if (calm.matches) return;
    parts.push({life, draw, t: -delay});
    if (!raf) { last = performance.now(); raf = requestAnimationFrame(frame); }
  }
  function toned(path, pal, lw, off, fill) {
    g.strokeStyle = pal.line; g.lineWidth = lw * 2; g.stroke(path);
    g.save(); g.clip(path);
    g.fillStyle = pal.shade; g.fill(path);
    g.translate(-off * .7, -off);
    g.fillStyle = fill || pal.fill; g.fill(path);
    g.restore();
  }
  const fx = {
    burst(x, y, r, pal = DAY, spikes = 15, life = .42) {
      const j = Array.from({length: spikes * 2}, (_, i) => i % 2 ? rnd(.34, .5) : rnd(.75, 1.15)), rot = rnd(TAU);
      const pins = Array.from({length: 9}, (_, i) => [i / 9 * TAU + rnd(.5), rnd(1.25, 1.8), rnd(.03, .055)]);
      const star = (R, turn, inner) => {
        const p = new Path2D();
        j.forEach((m, i) => { const a = rot + turn + i / j.length * TAU, q = R * (i % 2 ? m * inner : m); p.lineTo(x + Math.cos(a) * q, y + Math.sin(a) * q); });
        p.closePath(); return p;
      };
      add(life, k => {
        const R = r * easeOut(clamp(k / .3)), hollow = 1 + easeIn(clamp((k - .35) / .65)) * 1.3, r0 = R * .6 * Math.min(1.9, hollow);
        g.fillStyle = pal.accent;
        for (const [a, l, w] of pins) if (R * l > r0) {
          g.beginPath();
          g.moveTo(x + Math.cos(a - w) * r0, y + Math.sin(a - w) * r0);
          g.lineTo(x + Math.cos(a) * R * l, y + Math.sin(a) * R * l);
          g.lineTo(x + Math.cos(a + w) * r0, y + Math.sin(a + w) * r0);
          g.fill();
        }
        // The core opens up instead of covering what was hit.
        const ring = star(R * 1.16, .19, hollow), hole = clamp((k - .12) / .6);
        g.save();
        if (hole > 0) { const c = new Path2D(); c.rect(x - r * 3, y - r * 3, r * 6, r * 6); c.arc(x, y, R * 1.05 * easeOut(hole), 0, TAU); g.clip(c, "evenodd"); }
        g.fillStyle = pal.shade; g.fill(ring); g.strokeStyle = pal.line; g.lineWidth = 1.4; g.stroke(ring);
        toned(star(R * .84, 0, hollow), pal, 1.5, 3);
        g.restore();
      });
    },
    shards(x, y, n, speed, size, pal = DAY, fill, dir = -Math.PI / 2, arc = TAU) {
      for (let i = 0; i < n; i++) {
        const a = dir + rnd(-arc, arc) / 2, v = speed * rnd(.5, 1.15), s = size * rnd(.6, 1.5), spin = rnd(-7, 7);
        const pts = [[-1.4, .1], [-.6, -.7], [1.2, -.45], [1.5, .15], [.4, .75]].map(([p, q]) => [p * rnd(.8, 1.2), q * rnd(.8, 1.2)]);
        add(rnd(.6, 1), (k, t) => {
          const sc = s * (1 - easeIn(clamp((k - .6) / .4)));
          g.translate(x + Math.cos(a) * v * t, y + Math.sin(a) * v * t + 420 * t * t);
          g.rotate(spin * t + a);
          const p = new Path2D(); pts.forEach(([u, w]) => p.lineTo(u * sc, w * sc)); p.closePath();
          toned(p, pal, 1.2, sc * .4, fill);
        });
      }
    },
    puff(x, y, size, vx, vy, pal = DAY, life = .85) {
      const lobes = [[0, 0, size, 0, 1]].concat(Array.from({length: 5}, (_, i) => [i / 5 * TAU + rnd(.6), rnd(.25, .9) * size, rnd(.55, 1) * size, rnd(TAU), rnd(.6, 1.3)]));
      add(life, (k, t) => {
        const grow = easeBack(clamp(t / .22)), die = 1 - easeIn(clamp((k - .55) / .45)), e = easeOut(k), p = new Path2D();
        for (const [a, d, r, ph, sp] of lobes) {
          const an = a + t * .9 * sp, ds = d * (.5 + e * .9), rr = Math.max(0, r * grow * die * (1 + Math.sin(t * 9 + ph) * .05));
          const cx = x + vx * e + Math.cos(an) * ds, cy = y + vy * e + Math.sin(an) * ds - e * 5 * sp;
          p.moveTo(cx + rr, cy); p.arc(cx, cy, rr, 0, TAU);
        }
        toned(p, pal, 1.6, size * .28);
      });
    },
    // A straight blade from point to point, the same thin lens as on the icon.
    blade(x1, y1, x2, y2, thick, pal = DAY, life = .4) {
      const dx = x2 - x1, dy = y2 - y1, len = Math.hypot(dx, dy), a = Math.atan2(dy, dx);
      add(life, k => {
        const head = easeOut(clamp(k / .3)), tail = easeIn(clamp((k - .3) / .7));
        if (head - tail < .01) return;
        g.translate(x1, y1); g.rotate(a);
        const s = len * tail, e = len * head, m = (s + e) / 2, T = thick * (1 - .6 * tail);
        const lens = q => { const p = new Path2D(); p.moveTo(s, 0); p.quadraticCurveTo(m, -q, e, 0); p.quadraticCurveTo(m, q, s, 0); return p; };
        const p = lens(T);
        g.strokeStyle = pal.ink; g.lineWidth = 3; g.stroke(p); g.fillStyle = pal.accent; g.fill(p);
        g.fillStyle = "#fff"; g.fill(lens(T * .4));
      });
    },
    word(name, x, y, width, rot = -.12, pal = DAY, life = .95, delay = 0) {
      const [w, h, path] = WORDS[name], k0 = width / w;
      let sx = .2, v = 0;
      // Keep the lettering inside the page on narrow screens.
      x = clamp(x, width / 2 + 8, Math.max(width / 2 + 8, document.documentElement.clientWidth - width / 2 - 8));
      add(life, (k, t, dt) => {
        v += ((1 - sx) * 520 - v * 17) * dt; sx += v * dt;
        const sc = Math.max(0, sx * (1 - easeIn(clamp((k - .86) / .14)))) * k0;
        g.translate(x + Math.sin(t * 31) * .8, y + Math.cos(t * 27) * .8);
        g.rotate(rot + Math.sin(t * 6) * .03); g.scale(sc, sc); g.translate(-w / 2, -h / 2);
        g.strokeStyle = pal.ink; g.lineWidth = w * .05; g.stroke(path);
        g.fillStyle = pal.accent; g.fill(path);
      }, delay);
    }
  };
  const box = el => { const r = el.getBoundingClientRect(); return {x: r.left + scrollX, y: r.top + scrollY, w: r.width, h: r.height, cx: r.left + scrollX + r.width / 2, cy: r.top + scrollY + r.height / 2}; };
  const wait = ms => new Promise(r => setTimeout(r, ms));
  function onView(el, fn, amount = .45) {
    const io = new IntersectionObserver(e => { if (e[0].isIntersecting) { io.disconnect(); fn(); } }, {threshold: amount});
    io.observe(el);
  }

  // ---- The seal ----
  const NS = "http://www.w3.org/2000/svg";
  const svg = (tag, attrs, parent) => { const e = document.createElementNS(NS, tag); for (const k in attrs) e.setAttribute(k, attrs[k]); parent?.append(e); return e; };
  const sealBtn = $("seal-btn"), hero = $("hero"), holder = $("seal-pieces"), move = $("seal-move"), blade = $("blade");
  const WHOLE = [[120, 120], [920, 120], [920, 920], [120, 920]];
  const REST = [[168.4, 832.7], [855.6, 191.3]]; // the blade line of the icon
  let pieces = [], sealRaf = 0, sealLast = 0, idle = 0, run = 0, striking = false, sharp = 0, sharpTo = 0;

  function setPieces(list) {
    holder.replaceChildren();
    pieces = list.map((p, i) => {
      const cp = svg("clipPath", {id: "cut-" + i}, holder);
      svg("polygon", {points: p.poly.map(q => q.map(n => n.toFixed(1)).join()).join(" ")}, cp);
      const el = svg("g", {}, holder);
      svg("use", {href: "#seal"}, svg("g", {"clip-path": `url(#cut-${i})`}, el));
      return {x: 0, y: 0, vx: 0, vy: 0, tx: 0, ty: 0, ...p, el};
    });
    paint();
  }
  function paint() {
    for (const p of pieces) p.el.setAttribute("transform", `translate(${p.x.toFixed(2)},${p.y.toFixed(2)})`);
    blade.setAttribute("transform", `translate(512,512) rotate(-43) scale(${Math.max(sharp, .001).toFixed(3)},1) rotate(43) translate(-512,-512)`);
    blade.style.visibility = sharp > .01 ? "visible" : "hidden";
  }
  function step(now) {
    const dt = Math.min((now - sealLast) / 1000, .034) / 2;
    sealLast = now;
    let moving = Math.abs(sharpTo - sharp) > .004;
    for (let i = 0; i < 2; i++) for (const p of pieces) {
      p.vx += ((p.tx - p.x) * 260 - p.vx * 17) * dt; p.vy += ((p.ty - p.y) * 260 - p.vy * 17) * dt;
      p.x += p.vx * dt; p.y += p.vy * dt;
      if (Math.abs(p.tx - p.x) + Math.abs(p.ty - p.y) > .15 || Math.abs(p.vx) + Math.abs(p.vy) > 2) moving = true;
    }
    sharp += (sharpTo - sharp) * Math.min(1, dt * 44);
    if (!moving) { for (const p of pieces) { p.x = p.tx; p.y = p.ty; } sharp = sharpTo; }
    paint();
    sealRaf = moving ? requestAnimationFrame(step) : 0;
  }
  function wake() { if (!sealRaf) { sealLast = performance.now(); sealRaf = requestAnimationFrame(step); } }
  const area = q => Math.abs(q.reduce((s, [x, y], i) => { const [u, v] = q[(i + 1) % q.length]; return s + x * v - u * y; }, 0)) / 2;
  function half(poly, [px, py], [nx, ny]) { // keep the side the normal points to
    const out = [], d = ([x, y]) => (x - px) * nx + (y - py) * ny;
    poly.forEach((a, i) => {
      const b = poly[(i + 1) % poly.length], da = d(a), db = d(b);
      if (da >= 0) out.push(a);
      if ((da >= 0) !== (db >= 0)) { const t = da / (da - db); out.push([a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t]); }
    });
    return out;
  }
  function cut(a, b, gap, kick) {
    const len = Math.hypot(b[0] - a[0], b[1] - a[1]), n = [(b[1] - a[1]) / len, -(b[0] - a[0]) / len], next = [];
    for (const p of pieces) for (const s of [1, -1]) {
      const m = [n[0] * s, n[1] * s], poly = half(p.poly, a, m);
      if (poly.length > 2 && area(poly) > 1500) next.push({poly, x: p.x, y: p.y, vx: p.vx + m[0] * kick, vy: p.vy + m[1] * kick, tx: p.tx + m[0] * gap, ty: p.ty + m[1] * gap});
    }
    setPieces(next); wake();
  }
  // Seal units to page pixels and back: the group is rotated, so go through its matrix.
  const toPage = (x, y) => { const p = new DOMPoint(x, y).matrixTransform(move.parentNode.getScreenCTM()); return [p.x + scrollX, p.y + scrollY]; };
  const toSeal = (x, y) => { const p = new DOMPoint(x, y).matrixTransform(move.parentNode.getScreenCTM().inverse()); return [p.x, p.y]; };

  function restCut() { // the cut from the icon, always the last word
    sharpTo = 1;
    const [x1, y1] = toPage(130, 868), [x2, y2] = toPage(900, 150), b = box(sealBtn);
    fx.blade(x1, y1, x2, y2, b.w * .035);
    fx.word("shu", b.x + b.w * .2, b.y + b.h * .16, b.w * .32, -.2);
    fx.shards(b.cx, b.cy, 7, 260, 6, DAY, "#CF2674");
    cut(...REST, 14.4, 520);
  }
  function drops() {
    const d = $("drops"); d.replaceChildren();
    // Ink thrown past the left, top and right edges; the hint sits below.
    for (let i = 0; i < 11; i++) {
      const side = i % 3, along = rnd(-250, 250), out = rnd(318, 388), s = rnd(3, 12);
      const cx = 512 + (side === 0 ? -out : side === 1 ? out + 16 : along), cy = 512 + (side === 2 ? -out : along), a = Math.atan2(cy - 512, cx - 512) * 180 / Math.PI;
      svg("ellipse", {cx, cy, rx: s * rnd(1, 1.8), ry: s, transform: `rotate(${a} ${cx} ${cy})`, fill: "#CF2674"}, d);
    }
  }
  async function strike() {
    const me = ++run;
    clearTimeout(idle);
    striking = true; sharp = sharpTo = 0;
    setPieces([{poly: WHOLE}]);
    $("drops").replaceChildren(); $("focus").classList.remove("on");
    sealBtn.classList.remove("wait");
    const fall = move.animate([
      {transform: "translate(40px,-150px) scale(1.75) rotate(9deg)", opacity: 0},
      {transform: "translate(34px,-130px) scale(1.65) rotate(8deg)", opacity: 1, offset: .35, easing: "cubic-bezier(.7,0,1,.6)"},
      {transform: "none", opacity: 1}
    ], {duration: 430});
    move.style.transformOrigin = "512px 512px";
    await fall.finished.catch(() => {});
    if (me !== run) return;
    move.animate([{transform: "scale(.93)"}, {transform: "scale(1.035)", offset: .4}, {transform: "none"}], {duration: 260, easing: "ease-out"});
    const b = box(sealBtn), R = b.w * .5;
    drops(); $("focus").classList.add("on");
    hero.classList.remove("shake"); void hero.offsetWidth; hero.classList.add("shake");
    fx.burst(b.cx, b.cy, R * 1.12, DAY, 21, .5);
    fx.shards(b.cx, b.cy, 14, 520, 9);
    for (const [dx, dy] of [[-1, .55], [1, .6], [-.95, -.6], [1, -.5], [-.3, 1], [.45, 1]]) fx.puff(b.cx + dx * R * .82, b.cy + dy * R * .82, b.w * rnd(.035, .055), dx * 60, dy * 34 - 8);
    fx.word("don", b.x + b.w * .84, b.y + b.h * .13, b.w * .44, .16, DAY, 1.15);
    await wait(620);
    if (me !== run) return;
    restCut();
    striking = false;
  }
  function swipe(a, b) {
    if (striking || pieces.length > 14) return;
    const w = box(sealBtn).w, p = toPage(...a), q = toPage(...b);
    const ux = (q[0] - p[0]) * .12, uy = (q[1] - p[1]) * .12;
    if (sharp > .5) { sharp = sharpTo = 0; }
    fx.blade(p[0] - ux, p[1] - uy, q[0] + ux, q[1] + uy, w * .026);
    fx.shards((p[0] + q[0]) / 2, (p[1] + q[1]) / 2, 5, 240, 5, DAY, "#CF2674");
    if (pieces.length > 5) fx.word("zubaan", p[0], p[1] - 30, w * .3, -.1);
    cut(a, b, 17, 430);
    const me = ++run;
    clearTimeout(idle);
    idle = setTimeout(async () => { // the pieces pull together, then the icon's own cut lands again
      striking = true;
      for (const s of pieces) { s.tx = s.ty = 0; }
      wake(); await wait(520);
      if (me !== run) return;
      setPieces([{poly: WHOLE}]);
      move.animate([{transform: "scale(1.04)"}, {transform: "none"}], {duration: 200});
      await wait(260);
      if (me !== run) return;
      restCut(); striking = false;
    }, 1700);
  }
  // A pointer that enters the seal and leaves on the far side quickly enough is a cut.
  let enter = null;
  const inside = ([x, y]) => x > 225 && x < 798 && y > 225 && y < 798;
  let swiped = 0;
  hero.addEventListener("pointermove", e => {
    if (calm.matches) return;
    const p = toSeal(e.clientX, e.clientY), now = performance.now();
    if (inside(p)) { enter ??= {p, t: now}; enter.last = p; return; }
    if (enter) {
      const far = Math.hypot(p[0] - enter.p[0], p[1] - enter.p[1]);
      if (far > 330 && now - enter.t < 480) { swipe(enter.p, enter.last); swiped = now; }
    }
    enter = null;
  });
  sealBtn.addEventListener("click", () => { if (!calm.matches && performance.now() - swiped > 350) strike(); });
  sealBtn.addEventListener("dragstart", e => e.preventDefault());

  function focusLines() { // manga focus lines that converge on the seal
    const s = $("focus"), r = hero.getBoundingClientRect(), b = sealBtn.getBoundingClientRect();
    const cx = b.left - r.left + b.width / 2, cy = b.top - r.top + b.height / 2, far = Math.hypot(r.width, r.height);
    s.setAttribute("viewBox", `0 0 ${r.width} ${r.height}`); s.replaceChildren();
    for (let i = 0; i < 96; i++) {
      const a = (i + rnd(.8)) / 96 * TAU;
      // Leave the text clean: it is to the left, or below on narrow screens.
      if (innerWidth > 880 ? Math.cos(a) < -.35 : Math.sin(a) > .1) continue;
      const w = rnd(.005, .02), d = b.width * rnd(.54, .72), pt = (q, l) => `${(cx + Math.cos(q) * l).toFixed(1)},${(cy + Math.sin(q) * l).toFixed(1)}`;
      svg("polygon", {points: `${pt(a, d)} ${pt(a - w, far)} ${pt(a + w, far)}`}, s);
    }
  }
  focusLines();
  let rz; addEventListener("resize", () => { clearTimeout(rz); rz = setTimeout(focusLines, 150); });
  setPieces([{poly: WHOLE}]);
  if (calm.matches) { // the finished icon, no movement
    cut(...REST, 14.4, 0);
    for (const p of pieces) { p.x = p.tx; p.y = p.ty; }
    sharp = sharpTo = 1; paint(); drops(); $("focus").classList.add("on");
  } else {
    sealBtn.classList.add("wait");
    Promise.race([document.fonts?.ready, wait(900)]).then(() => wait(250)).then(strike);
  }

  // ---- Tunnel demo ----
  const night = $("cut"), cutBtn = $("cut-btn");
  const glyph = new Path2D($("glyph").getAttribute("d"));
  const lanes = [...document.querySelectorAll(".lane")].map(el => {
    const c = el.querySelector("canvas");
    return {el, c, g: c.getContext("2d"), stop: el.dataset.lane === "stop", dots: [], gap: 0, open: 0, seal: 0, sealV: 0, next: 0};
  });
  let isCut = false, laneRaf = 0, laneLast = 0, laneSeen = false;
  function laneDraw(L, dt) {
    const c = L.c, d = Math.min(devicePixelRatio || 1, 2), w = c.clientWidth, h = c.clientHeight, q = L.g;
    if (c.width !== Math.round(w * d) || c.height !== Math.round(h * d)) { c.width = Math.round(w * d); c.height = Math.round(h * d); }
    q.setTransform(d, 0, 0, d, 0, 0); q.clearRect(0, 0, w, h); q.lineJoin = q.lineCap = "round";
    const y = h / 2, small = w < 420, r = small ? 5 : 7, x0 = w * (small ? .46 : .26), x1 = w * (small ? .9 : .84), mid = (x0 + x1) / 2, th = small ? 19 : 24;
    const wallX = x0 - (small ? 25 : 40), low = h - r - 9, sp = small ? 95 : 190;
    L.gap += ((isCut ? 1 : 0) - L.gap) * Math.min(1, dt * 14);

    // wire
    q.strokeStyle = "#6E66B8"; q.lineWidth = 3; q.setLineDash([]);
    q.beginPath(); q.moveTo(0, y); q.lineTo(x0, y); q.moveTo(x1, y); q.lineTo(w, y); q.stroke();
    if (!L.stop && L.gap > .05) { // the bypass route
      q.globalAlpha = L.gap; q.strokeStyle = "#FF5FA8"; q.setLineDash([2, 10]);
      q.beginPath(); q.moveTo(w * .04, y); q.lineTo(w * .16, low); q.lineTo(w * .88, low); q.lineTo(w * .97, y); q.stroke();
      q.setLineDash([]); q.globalAlpha = 1;
    }
    // packets
    L.next -= dt;
    const held = L.dots.filter(p => p.held).length, cap = Math.floor((wallX - r) / (r * 2 + 5));
    if (L.next <= 0 && !(L.stop && isCut && L.dots.filter(p => p.x < wallX).length >= cap)) { L.dots.push({x: -r, y, leak: isCut && !L.stop}); L.next = small ? .42 : .3; }
    let ahead = 0;
    L.dots.sort((a, b) => b.x - a.x);
    for (const p of L.dots) {
      let v = sp;
      p.held = false;
      if (L.stop && isCut && p.x < x0) {
        const lim = wallX - (small ? 20 : 30) - ahead * (r * 2 + 5); ahead++;
        if (p.x + v * dt >= lim) { p.x += (lim - p.x) * Math.min(1, dt * 16); p.held = true; continue; }
      }
      p.x += v * dt;
      if (p.leak) p.y = p.x < w * .16 ? y + (low - y) * clamp((p.x - w * .04) / (w * .12)) : p.x > w * .88 ? low + (y - low) * clamp((p.x - w * .88) / (w * .09)) : low;
      if (p.fall !== undefined) { p.from ??= p.y; p.fall += dt; p.y = p.from + 460 * p.fall * p.fall - p.up * p.fall; p.x -= v * .55 * dt; }
    }
    L.dots = L.dots.filter(p => p.x < w + r && p.y < h + 20);
    // tunnel halves
    const tube = (a, b, rot, px) => {
      q.save(); q.translate(px, y); q.rotate(rot * L.gap); q.translate(-px, -y);
      q.fillStyle = "#27234D"; q.strokeStyle = "#F2F0FF"; q.lineWidth = 2.5;
      q.beginPath(); q.roundRect(a, y - th, b - a, th * 2, 9); q.fill(); q.stroke();
      q.strokeStyle = "#4A409E"; q.lineWidth = 2; q.beginPath();
      for (let x = a + 22; x < b - 10; x += 26) { q.moveTo(x, y - th + 5); q.lineTo(x - 7, y + th - 5); }
      q.stroke(); q.restore();
    };
    const g2 = (small ? 13 : 26) * L.gap;
    if (L.gap < .02) tube(x0, x1, 0, x0); else { tube(x0, mid - g2, .07, x0); tube(mid + g2, x1, -.07, x1); }
    for (const p of L.dots) {
      q.fillStyle = p.leak ? "#FF5FA8" : "#B8B3FF"; q.strokeStyle = "#F2F0FF"; q.lineWidth = 2;
      q.beginPath(); q.roundRect(p.x - r, p.y - r, r * 2, r * 2, 4); q.fill(); q.stroke();
    }
    // the seal that blocks the way
    if (L.stop) {
      L.sealV += ((isCut ? 1 : 0) - L.seal) * 420 * dt - L.sealV * 24 * dt; L.seal += L.sealV * dt;
      if (L.seal > .02) {
        const s = (small ? 42 : 62) / 560, z = 2.2 - 1.2 * L.seal;
        q.save(); q.globalAlpha = clamp(L.seal * 1.4); q.translate(wallX, y); q.rotate(-.1); q.scale(s * z, s * z); q.translate(-512, -512);
        q.fillStyle = "#CF2674"; q.strokeStyle = "#F2F0FF"; q.lineWidth = 2.5 / s; q.beginPath(); q.rect(232, 232, 560, 560); q.fill(); q.stroke();
        q.fillStyle = "#fff"; q.fill(glyph); q.restore();
      }
    }
  }
  function laneTick(now) {
    const dt = Math.min((now - laneLast) / 1000, .034); laneLast = now;
    for (const L of lanes) laneDraw(L, dt);
    laneRaf = laneSeen && !calm.matches ? requestAnimationFrame(laneTick) : 0;
  }
  const settle = () => { for (let i = 0; i < 260; i++) for (const L of lanes) laneDraw(L, .02); };
  function setCut(v, effects = true) {
    isCut = v; night.classList.toggle("is-cut", v);
    for (const L of lanes) {
      const w = L.c.clientWidth;
      const drop = p => { p.fall = 0; p.up = rnd(20, 190); };
      if (v) for (const p of L.dots) if (p.x > w * (L.stop ? (w < 420 ? .3 : .24) : .03) && p.x < w * .84) drop(p); else if (!L.stop && p.x <= w * .03) p.leak = true;
      if (!v) for (const p of L.dots) if (p.leak) drop(p);
      if (!effects) continue;
      const b = box(L.c), x = b.x + b.w * .55;
      if (v) {
        fx.blade(x + 50, b.y - 26, x - 50, b.y + b.h + 20, 11, NIGHT);
        fx.shards(x, b.cy, 7, 240, 6, NIGHT);
        if (L.stop) fx.word("don", b.x + b.w * .2, b.y + 6, 92, -.14, NIGHT, 1, .12);
        else fx.word("zubaan", x - 80, b.y + 4, Math.min(170, b.w * .5), .1, NIGHT, 1);
      } else { fx.burst(x, b.cy, 34, NIGHT, 11, .34); if (L.stop) fx.word("kachi", x, b.y + 8, 96, -.1, NIGHT, .8); }
    }
    if (calm.matches) settle();
  }
  let touched = false;
  cutBtn.addEventListener("click", () => { touched = true; setCut(!isCut); });
  new IntersectionObserver(e => {
    laneSeen = e[0].isIntersecting;
    if (laneSeen && !laneRaf && !calm.matches) { laneLast = performance.now(); laneRaf = requestAnimationFrame(laneTick); }
  }).observe($("lanes"));
  settle();
  if (!calm.matches) onView($("lanes"), () => setTimeout(() => { if (!touched) setCut(true); }, 1500), .7);
  addEventListener("resize", () => { if (calm.matches) settle(); });

  // ---- Panels ----
  const press = (group, btn) => { for (const b of group.querySelectorAll("[aria-pressed]")) b.setAttribute("aria-pressed", String(b === btn)); };

  $("toggle").addEventListener("click", e => {
    const t = e.currentTarget, on = t.getAttribute("aria-checked") !== "true", b = box(t);
    t.setAttribute("aria-checked", String(on)); $("menu-ui").classList.toggle("is-on", on);
    if (on) {
      fx.burst(b.cx + 12, b.cy, 52); fx.shards(b.cx, b.cy, 8, 230, 6);
      fx.puff(b.x - 6, b.cy + 12, 10, -26, 6); fx.puff(b.x + b.w + 6, b.cy + 10, 11, 28, 4);
      fx.word("don", b.cx, b.y - 40, 120, -.12);
    } else { fx.puff(b.x, b.cy + 8, 9, -24, 2); fx.word("kachi", b.cx, b.y - 26, 78, -.1, DAY, .7); }
  });

  $("chips").addEventListener("click", e => {
    const b = e.target.closest(".chip"); if (!b) return;
    press($("chips"), b);
    $("link").textContent = b.dataset.link;
    const k = $("kind"); k.textContent = b.textContent;
    k.classList.remove("pop"); void k.offsetWidth; k.classList.add("pop");
    const r = box(k); fx.word("kachi", r.cx, r.y - 24, 74, -.1, DAY, .6);
  });

  const srv = [...document.querySelectorAll(".srv")];
  let live = 0, busy = false;
  const ms = ["41", "58"];
  function servers(down = -1) {
    srv.forEach((s, i) => { s.classList.toggle("live", i === live && i !== down); s.classList.toggle("down", i === down); s.querySelector(".ms").textContent = i === down ? "×" : ms[i] + " ms"; });
  }
  servers();
  $("fail-btn").addEventListener("click", async () => {
    if (busy) return; busy = true;
    const old = live, a = box(srv[old]), quiet = calm.matches;
    fx.blade(a.x + a.w * .75, a.y - 16, a.x + a.w * .35, a.y + a.h + 16, 8); fx.shards(a.cx, a.cy, 6, 200, 5);
    servers(old);
    await wait(quiet ? 0 : 800);
    live = 1 - old; servers(old);
    const b = box(srv[live]); fx.puff(b.x, b.cy, 10, -20, 0); fx.word("shakin", b.x + b.w * .74, b.y - 6, 120, -.08);
    await wait(quiet ? 0 : 1500);
    servers(); busy = false;
  });

  $("apps-ui").addEventListener("click", e => {
    const b = e.target.closest("button"); if (!b || b.getAttribute("aria-pressed") === "true") return;
    press(b.parentNode, b);
    const r = box(b), kind = b.dataset.route;
    if (kind === "block") { fx.burst(r.cx, r.cy, 34); fx.word("don", r.cx, r.y - 22, 84); }
    else fx.word(kind === "direct" ? "shu" : "kachi", r.cx, r.y - 18, 78, -.1, DAY, .65);
  });

  const stamps = [...document.querySelectorAll(".stamp")];
  let checking = false;
  async function check() {
    if (calm.matches || checking) return; checking = true;
    for (const s of stamps) { s.classList.add("off"); s.classList.remove("land"); }
    await wait(350);
    for (const [i, s] of stamps.entries()) {
      s.classList.remove("off"); s.classList.add("land");
      await wait(210);
      const b = box(s); fx.burst(b.cx, b.cy, 38, DAY, 13, .3);
      if (i === 3) { fx.word("pon", b.x + 30, b.y - 6, 100, -.12); fx.shards(b.cx, b.cy, 8, 220, 5, DAY, "#CF2674"); }
      await wait(260);
    }
    checking = false;
  }
  $("check-btn").addEventListener("click", check);
  onView($("checks"), check, .7);

  // ---- Closing seal ----
  const end = document.querySelector(".end-glyph");
  onView(end, () => {
    const b = box(end);
    if (!calm.matches) { fx.blade(b.x - 10, b.y + b.h + 10, b.x + b.w + 10, b.y - 10, 15); fx.word("shakin", b.x + b.w * .7, b.y + b.h * .06, Math.min(190, b.w * .6), -.12, DAY, 1, .1); }
    setTimeout(() => end.classList.add("apart"), calm.matches ? 0 : 130);
  }, .7);

  // The second download button drives the verified download above and repeats its status.
  const main = $("download-btn"), two = $("download-2"), status = $("download-status"), status2 = $("status-2");
  let seen = "";
  two.addEventListener("click", () => main.click());
  new MutationObserver(() => {
    two.disabled = main.disabled;
    const state = status.dataset.state, amount = $("download-amount");
    status2.textContent = state === "ready" ? "" : status.textContent + (amount.hidden ? "" : " " + amount.textContent);
    if (state === "done" && seen === "loading") {
      const b = box($("download-progress"));
      fx.burst(b.cx, b.cy, 46, DAY, 13, .34); fx.shards(b.cx, b.cy, 8, 220, 5, DAY, "#CF2674"); fx.word("pon", b.cx + 34, b.y - 14, 104, -.12);
    }
    seen = state;
  }).observe(document.querySelector(".hero-copy"), {subtree: true, childList: true, characterData: true, attributes: true, attributeFilter: ["disabled", "data-state", "hidden"]});
})();
