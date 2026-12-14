"""Ask the LLM of the lab from code (README part 21). The connection remote-llm of the project gives the
workbench OPENAI_BASE_URL, OPENAI_MODEL and OPENAI_API_KEY; the server is vLLM, OpenAI API."""
import os
import requests

question = "In three short sentences: what does GitOps Zero Touch Provisioning do?"
reply = requests.post(
    f"{os.environ['OPENAI_BASE_URL']}/chat/completions",
    headers={"Authorization": f"Bearer {os.environ['OPENAI_API_KEY']}"},
    json={"model": os.environ["OPENAI_MODEL"], "max_tokens": 1000,   # the model reasons first: room for both
          "messages": [{"role": "user", "content": question}]},
    timeout=120,
)
print(reply.json()["choices"][0]["message"]["content"])
