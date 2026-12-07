import logging
import os
from functools import lru_cache
from typing import Literal

from dotenv import load_dotenv
from fastapi import FastAPI, HTTPException
from langchain_core.messages import AIMessage, HumanMessage, SystemMessage
from langchain_openai import ChatOpenAI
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
    # ChatOpenAI reads OPENAI_API_KEY from the environment.
    return ChatOpenAI(model=os.getenv("OPENAI_MODEL", "gpt-4o-mini"))


@app.get("/health")
def health():
    return {"status": "ok"}


@app.post("/chat", response_model=ChatResponse)
def chat(request: ChatRequest):
    messages = [SystemMessage(content=SYSTEM_PROMPT)]
    for item in request.history:
        message_type = HumanMessage if item.role == "user" else AIMessage
        messages.append(message_type(content=item.content))
    messages.append(HumanMessage(content=request.message))

    try:
        response = get_llm().invoke(messages)
    except Exception:
        logger.exception("OpenAI request failed")
        raise HTTPException(status_code=502, detail="The language model request failed.")

    return ChatResponse(reply=response.text)
