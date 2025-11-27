# Encrypted Learning Path

**Private module completion on Zama FHEVM + Relayer SDK**

This project is a fully on-chain learning path where both your quiz scores and pass/fail status are **stored and processed in encrypted form** using Zama’s FHEVM. The smart contract evaluates whether you pass a module without ever seeing your cleartext score, and the frontend lets you privately decrypt your own results via the Relayer SDK.

> TL;DR – You submit an **encrypted score**, the contract does an **encrypted comparison** against an **encrypted passing threshold**, and only you can decrypt whether you passed.

---

## 🌐 High‑level overview

* **4 learning modules** (FHE basics → capstone).
* For each module, the contract stores:

  * an **encrypted passing score** (`euint16`), and
  * an optional **prerequisite module** that must be passed first.
* Learners submit **encrypted scores** for any module.
* The contract computes **pass/fail under FHE** and stores an **encrypted boolean** flag.
* The learner privately decrypts the score + pass flag via **`userDecrypt`** in the Relayer SDK.
* Optionally, the contract can expose a **public certificate flag** for a given module (design already baked into the ABI).

All arithmetic and comparisons in the contract are done on encrypted integers using Zama’s FHEVM types. The cleartext score and thresholds never appear on-chain.

---

## 🎯 Scoring & "winning" model

Conceptually, each module is a small “game” you can win by reaching the passing score.

1. **Admin configures a module**

   * Admin (contract owner) calls `createModule` / `updateModule` with:

     * `moduleId` – numeric ID (1–4 in the demo UI).
     * `prerequisiteModuleId` – 0 or another module ID.
     * `encPassingScore` – handle for an encrypted `uint16` threshold.
     * `proof` – encryption proof from the Relayer SDK.
   * The contract stores the encrypted threshold and prerequisite.

2. **Learner submits an attempt**

   * Frontend creates an **encrypted input buffer** via `relayer.createEncryptedInput`.
   * It calls `buf.add16(score)` where `score` is the user’s numeric score.
   * After `buf.encrypt()`, we get:

     * `handles[0]` – encrypted score handle (FHE ciphertext reference).
     * `inputProof` – proof that the ciphertext is well‑formed.
   * Frontend sends a transaction to `submitModuleAttempt(moduleId, handles[0], inputProof)`.

3. **On‑chain pass/fail computation** (conceptual)

   * Contract loads:

     * encrypted passing score for `moduleId`.
     * encrypted score from the attempt.
   * It performs an **encrypted comparison** under FHE:

     * `passed = (encScore >= encPassingScore)`.
   * Result is stored as an **encrypted boolean ebool** and associated with `(learner, moduleId)`.

4. **Decrypting the result (who actually "won")**

   * Frontend calls `getMyModuleHandles(moduleId)` which returns:

     * `scoreHandle` – encrypted score handle.
     * `passHandle` – encrypted boolean handle.
     * `decided` – plain `bool` indicating if the module has a recorded result.
   * If `decided` is true, the frontend calls `userDecrypt` via the Relayer SDK using EIP‑712 signing.
   * The SDK returns clear values for both handles:

     * `score` – your decrypted numeric score.
     * `pass` – `true` if you **won** (passed), `false` otherwise.
   * Only the learner’s browser sees these cleartext values.

5. **Local progression (learning path)**

   * The frontend keeps a local `passedModules` set.
   * After each decrypt:

     * If `pass === true`, module X is marked as completed and module X+1 becomes “ready”.
     * If `pass === false`, the learner can resubmit a higher score at any time.

---

## 🧩 Interface walkthrough

The UI is a single‑page app with three main blocks:

### 1. **Course modules sidebar**

Left side panel showing your learning path.

* Each module displays:

  * module number and name,
  * short description,
  * a local status:

    * **Ready to attempt** – first module or previous module locally passed.
    * **Locked until previous module passes** – waiting on prerequisite.
    * **Completed (locally)** – you’ve decrypted a passing result for that module.
* Clicking a module:

  * sets it as **active**,
  * updates the active module selector in the main panel,
  * refreshes on‑chain metadata (configured / prerequisite info).

> Note: this sidebar is **purely local state** derived from your decrypted results. The contract only stores encrypted data.

---

### 2. **Submit encrypted module attempt**

This is where learners “play” each module.

Fields & controls:

1. **Active module selector**

   * Dropdown with all modules from the local course map.
   * Changing it:

     * switches the `moduleId` used in all calls,
     * refreshes the module metadata badge (ID + prerequisite),
     * clears the last decrypted result display.

2. **Score input**

   * Numeric field: `0 – 65535` (fits `uint16`).
   * You type your raw score (e.g. `73`).

3. **Encrypt & submit** button

   * Flow when clicked:

     1. Validate that wallet is connected and score is in range.
     2. Build an encrypted input buffer for the active module and your address.
     3. Add the score as `add16(score)`.
     4. Call `encrypt()` to get `handles[0]` and `inputProof`.
     5. Send a transaction to `submitModuleAttempt` with `(moduleId, handles[0], proof)`.
     6. Show the tx hash and “Attempt submitted ✓” once confirmed.

---

### 3. **Inspect your encrypted result**

This block lets the learner privately decrypt their last attempt.

Controls:

* **Decrypt for me (signed)** button

  * When clicked:

    1. Calls `getMyModuleHandles(moduleId)` to fetch `scoreHandle`, `passHandle`, `decided`.
    2. If `decided` is false, show a hint that no attempt exists.
    3. If handles exist, build a decryption request with both handles.
    4. Generate a short‑lived keypair and EIP‑712 payload via the Relayer SDK.
    5. Ask the wallet to `signTypedData` for this request.
    6. Call `userDecrypt` with the signed payload.

Display:

* **Last decrypted score**

  * Shows your numeric score in plaintext.
  * Always rendered from the `userDecrypt` result (never from on‑chain data).

* **Last decrypted pass flag**

  * Shows `passed (true)` or `not passed (false)`.
  * Colored green/red for quick visual feedback.

* **Local unlocking note**

  * If passed, explains that the next module is now flagged as “ready” in the sidebar.
  * If not passed, reminds you that you can resubmit a higher score.

> All decryption happens via the Relayer SDK. The contract never sees the cleartext scores or pass flags.

---

### 4. **Admin · Configure modules**

Owner‑only block for defining the learning path.

Fields:

* **Module ID** – which module you’re configuring.
* **Prerequisite module ID** – 0 if none, or the ID of a previous module.
* **Passing score** – numeric threshold (`uint16`) the learner must reach or exceed.

Flow:

1. Admin connects with the owner wallet.
2. The app checks `owner()` and updates the role badge (`role: owner` / `role: viewer`).
3. Admin fills in module parameters and clicks **Encrypt & create / update**.
4. Frontend encrypts the passing score with `add16(passingScore)` and sends it to the contract using either:

   * `createModule` (first time), or
   * `updateModule` (module already exists).
5. Once the tx is confirmed, the module metadata is reloaded.

If a non‑owner tries to use this section, the frontend rejects the action with a clear error.

---

## 🛠️ Project structure

A typical layout for this project looks like this:

```text
.
├── contracts/
│   └── EncryptedCourseProgress.sol   # FHEVM smart contract: modules, attempts, pass flags
├── frontend/
│   ├── index.html                    # The single‑page app (this file)
│   └── assets/                       # Optional images / CSS / JS bundles
├── scripts/
│   ├── deploy.ts / deploy.js         # Contract deployment scripts (Hardhat/Foundry)
│   └── helpers.ts                    # Local utilities for testing
├── README.md                         # You are here
└── package.json / hardhat.config.*   # Tooling configuration
```

You can adapt the structure to your stack (Hardhat, Foundry, Vite, pure HTML, etc.) as long as:

* The **frontend** knows the deployed `CONTRACT_ADDRESS` on Sepolia.
* The **Relayer SDK** is initialized with the correct `RELAYER_URL` and `GATEWAY_URL`.
* The **contract** is compiled against Zama’s FHEVM and deployed to a compatible network.

---

## 🚀 Getting started

1. **Clone & install**

```bash
git clone <your-repo-url>
cd <your-repo-folder>
# install deps if you have a bundler / toolchain
npm install
```

2. **Configure environment**

* Set the deployed `EncryptedCourseProgress` contract address in the frontend (`CONTRACT_ADDRESS`).
* Make sure `CHAIN_ID_HEX` matches the target FHEVM (e.g. Sepolia‑compatible testnet).
* Update `RELAYER_URL` and `GATEWAY_URL` if you’re using a local proxy.

3. **Run frontend**

If using a dev server (e.g. Vite):

```bash
npm run dev
```

Or simply open `frontend/index.html` (or the built bundle) in a browser with MetaMask installed.

4. **Deploy contract (optional)**

If you want your own deployment:

* Compile and deploy `EncryptedCourseProgress.sol` to Sepolia/FHEVM.
* Fund the owner wallet with test ETH.
* Update the frontend `CONTRACT_ADDRESS` constant.

---

## 🔐 FHE & privacy guarantees

* **Scores are encrypted client‑side** before leaving the browser.
* **Passing thresholds are encrypted** by the admin and written once to the contract.
* The contract uses Zama FHEVM types to compute pass/fail **without ever seeing scores in the clear**.
* Learners decrypt their own results via **`userDecrypt` + EIP‑712 signing**.
* No one (including the contract owner) can see:

  * your raw score, or
  * whether you passed,
    unless you choose to share it or expose a public certificate in a future extension.

---

## 🧪 Ideas & extensions

Some natural next steps for this project:

* **Public completion certificates** – use `enablePublicCertificate` and `getModulePassHandlePublic` so third parties can verify that a given address passed a module, while the score itself stays encrypted.
* **More modules & branching paths** – trees of prerequisites instead of a simple linear path.
* **Badges / achievements** – encrypted stats on retry counts, completion time, etc.
* **Integration with real course content** – connect this scoring contract to an LMS / quiz engine.

---

## 🙏 Acknowledgements

Built for the Zama FHEVM ecosystem and inspired by other Zama hackathon projects demonstrating private yet verifiable on‑chain logic.

* [Zama](https://zama.ai) – FHEVM and tooling
* Zama Relayer SDK – `userDecrypt` / `publicDecrypt` flows

Feel free to fork, tweak, and extend this learning path for your own courses or FHE experiments.
