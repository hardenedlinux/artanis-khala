import { useState } from "react";
import { useQuery } from "@tanstack/react-query";
import { useTranslation } from "react-i18next";
import {
  api,
  keepVersion,
  replayVersion,
  streamChat,
  type ChatMessage,
  type KeepRecord,
  type ReplayResult,
} from "@/lib/api";
import { Button } from "@/components/ui/button";
import { Card, CardContent } from "@/components/ui/card";
import { Input } from "@/components/ui/input";
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from "@/components/ui/select";
import { Textarea } from "@/components/ui/textarea";

// A chat entry is a message plus, for an assistant reply, its provenance
// (the seed the reply drew with), the kept version of it when one was made,
// and the last replay's verdict.
type ChatEntry = ChatMessage & {
  options?: Record<string, unknown>;
  seed?: number | null;
  greedy?: boolean;
  keep?: KeepRecord;
  replay?: ReplayResult;
  keepError?: string;
};

export function ChatPage() {
  const { t } = useTranslation();
  const { data } = useQuery({ queryKey: ["models"], queryFn: api.models });
  const models = data?.models ?? [];
  const [model, setModel] = useState("");
  const [text, setText] = useState("");
  const [temperature, setTemperature] = useState(0);
  const [seed, setSeed] = useState(0);
  const [messages, setMessages] = useState<ChatEntry[]>([]);

  function update(index: number, change: Partial<ChatEntry>) {
    setMessages((current) => {
      const copy = [...current];
      copy[index] = { ...copy[index], ...change };
      return copy;
    });
  }

  async function send() {
    if (!model || !text) return;
    const options = { temperature, seed };
    const next: ChatEntry[] = [...messages, { role: "user", content: text, options }];
    const ask = next.map(({ role, content }) => ({ role, content }));
    setMessages([...next, { role: "assistant", content: "", options }]);
    setText("");
    const meta = await streamChat(model, ask, (token) => setMessages((current) => {
      const copy = [...current];
      copy[copy.length - 1] = { ...copy[copy.length - 1], content: copy[copy.length - 1].content + token };
      return copy;
    }), options);
    // Keep/replay re-runs the request with the seed the reply actually drew
    // with. An unset seed is filled in by the engine, so the sent options are
    // not enough: the reply's meta carries the drawn seed.
    update(messages.length + 1, {
      ...meta,
      options: { temperature, seed: meta.seed ?? seed },
    });
  }

  // The request that produced the assistant reply at index: every message
  // before it, with the options it was sent with.
  function requestFor(index: number) {
    return {
      messages: messages.slice(0, index).map(({ role, content }) => ({ role, content })),
      options: messages[index].options ?? { temperature, seed },
    };
  }

  async function keep(index: number) {
    const { messages: ask, options } = requestFor(index);
    try {
      const keep = await keepVersion(model, ask, options, messages[index].content);
      update(index, { keep, keepError: undefined });
    } catch (error) {
      update(index, { keepError: String(error) });
    }
  }

  async function replay(index: number) {
    const keep = messages[index].keep;
    if (!keep) return;
    try {
      update(index, { replay: await replayVersion(keep.replay_id) });
    } catch (error) {
      update(index, { keepError: String(error) });
    }
  }

  return <Card><CardContent className="space-y-4 pt-6">
    <Select value={model} onValueChange={setModel}><SelectTrigger><SelectValue placeholder={t("chat.model")} /></SelectTrigger><SelectContent>{models.map((item) => <SelectItem key={item.name} value={item.name}>{item.name}</SelectItem>)}</SelectContent></Select>
    <div className="flex items-end gap-3">
      <label className="text-sm space-y-1">
        <span className="block">{t("chat.temperature")}</span>
        <Input type="number" step="0.1" min="0" className="w-24" value={temperature} onChange={(event) => setTemperature(Number(event.target.value))} />
      </label>
      <label className="text-sm space-y-1">
        <span className="block">{t("chat.seed")}</span>
        <Input type="number" min="0" className="w-32" value={seed} onChange={(event) => setSeed(Number(event.target.value))} />
      </label>
    </div>
    <div className="space-y-3">{messages.length ? messages.map((message, index) => <div key={index}>
      <p><strong>{message.role}: </strong>{message.content}</p>
      {message.role === "assistant" && typeof message.seed === "number" && <div className="text-xs text-muted-foreground flex items-center gap-2">
        <span>
          {message.greedy ? t("chat.greedy") : t("chat.seedLine", { seed: message.seed })}
          {" · "}{t("chat.reproducible")}
        </span>
        {!message.keep && <Button variant="outline" size="sm" onClick={() => keep(index)}>{t("chat.keep")}</Button>}
        {message.keep && <>
          <span>{t("chat.kept", { id: message.keep.replay_id })}</span>
          <Button variant="outline" size="sm" onClick={() => replay(index)}>{t("chat.replay")}</Button>
        </>}
        {message.replay && <span>
          {message.replay.identical ? t("chat.identical") : t("chat.differs")}
          {" · "}{message.replay.guarantee}
        </span>}
        {message.keepError && <span>{message.keepError}</span>}
      </div>}
    </div>) : t("chat.empty")}</div>
    <Textarea value={text} onChange={(event) => setText(event.target.value)} placeholder={t("chat.messagePlaceholder")} />
    <Button onClick={send}>{t("chat.send")}</Button>
  </CardContent></Card>;
}
