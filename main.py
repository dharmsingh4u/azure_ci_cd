import logging
import os
from functools import lru_cache
from typing import Literal

from dotenv import load_dotenv
from fastapi import FastAPI, HTTPException
from langchain_core.messages import AIMessage, BaseMessage, HumanMessage, SystemMessage
from langchain_openai import ChatOpenAI
from langsmith import traceable
from pydantic import BaseModel, Field

load_dotenv()

logger = logging.getLogger(__name__)

SYSTEM_PROMPT = os.getenv("SYSTEM_PROMPT", "You are a helpful assistant.")

app = FastAPI(title="LangChain OpenAI Chatbot")


class Message(BaseModel):
    role: Literal["user", "assistant"]
    content: str


class ChatRequest(BaseModel):
    message: str = Field(min_length=1)
    history: list[Message] = Field(default_factory=list)


class ChatResponse(BaseModel):
    reply: str


@lru_cache
def get_llm() -> ChatOpenAI:
    # Not traced: it is cached, so only the first request would ever show a span.
    # ChatOpenAI reads OPENAI_API_KEY from the environment.
    return ChatOpenAI(model=os.getenv("OPENAI_MODEL", "gpt-4o-mini"))


@app.get("/health")
def health():
    return {"status": "ok"}


@traceable(name="build_messages", run_type="chain", tags=["prep"])
def build_messages(request: ChatRequest) -> list[BaseMessage]:
    """Turn the request into the list of messages sent to the model (no LLM call)."""
    messages: list[BaseMessage] = [SystemMessage(content=SYSTEM_PROMPT)]
    for item in request.history:
        message_type = HumanMessage if item.role == "user" else AIMessage
        messages.append(message_type(content=item.content))
    messages.append(HumanMessage(content=request.message))
    return messages


@traceable(name="call_llm", run_type="chain", tags=["llm-call"])
def call_llm(messages: list[BaseMessage]) -> str:
    """Call the model. The ChatOpenAI call shows up as a child run with token usage.

    Errors are NOT swallowed here, so the span records the real exception and
    traceback; chat() turns it into an HTTP 502 for the client.
    """
    model = get_llm()
    return model.invoke(messages).text


@traceable(name="chat_endpoint", run_type="chain", tags=["api"])
def run_chat(request: ChatRequest) -> ChatResponse:
    """Whole chat flow as one trace: build messages -> call model -> build response."""
    messages = build_messages(request)
    try:
        reply = call_llm(messages)
    except Exception:
        logger.exception("OpenAI request failed")
        raise HTTPException(status_code=502, detail="The language model request failed.")
    return ChatResponse(reply=reply)


@app.post("/chat", response_model=ChatResponse)
def chat(request: ChatRequest):
    return run_chat(request)
