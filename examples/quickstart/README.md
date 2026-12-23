# Quickstart: eAgent and a small local model

eAgent with nothing else: one container for eAgent, one for a model server. No GPU, no external service, no account.

- **eAgent**, built from this repository.
- **llama.cpp's server** (`ghcr.io/ggml-org/llama.cpp:server`) with Qwen2.5-3B-Instruct (Apache-2.0), 4-bit, on the
  CPU. The first start downloads it from Hugging Face, about 2 GB.

```sh
cd examples/quickstart
cp .env.example .env          # set EAGENT_API_TOKEN: head -c 32 /dev/urandom | base64
docker compose up -d          # wait for the model: docker compose ps shows llm healthy
./try.sh
```

`try.sh` creates an instance (a pump's assistant with the `calculate` tool) and asks it one question:

```
== an instance: a pump's assistant, with the calculate tool
created: pump-01 tools: ['calculate']
== a question
answer: The pump moves at a rate of 10 liters per second.
tools used: calculate (ok) | path: deep | took 15839 ms
```

The time is a laptop-class CPU's; a GPU model server answers in about a second.

**Another model:** any OpenAI-compatible endpoint will do (vLLM, Ollama, llama.cpp, a hosted API). Set
`VLLM_BASE_URL`, `VLLM_API_KEY` and `LLM_MODEL` in `compose.yml`. A remote endpoint also needs
`AGENTS_LOCAL_ONLY: "false"`: by default eAgent calls local addresses only.

**Stop:** `docker compose down`. Adding `-v` also removes the downloaded model and eAgent's data.
