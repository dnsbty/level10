const stock = '[data-card-anchor="stock"] svg';
const discard = '[data-card-anchor="discard"] svg';
const newCard = '[data-card-slot="new"] svg';

function groupCards(group) {
  return Array.from(group?.querySelectorAll(":scope > div > svg") ?? []);
}

function cardKeys(cards) {
  const copies = new Map();
  return cards.map((card) => {
    const face = card.innerHTML;
    const copy = copies.get(face) ?? 0;
    copies.set(face, copy + 1);
    return JSON.stringify([face, copy]);
  });
}

function snapshot(element) {
  if (!element) return null;
  return { rect: element.getBoundingClientRect(), image: element.cloneNode(true) };
}

function place(layer, { rect, image }) {
  const element = document.createElement("div");
  Object.assign(element.style, {
    position: "absolute",
    left: `${rect.left}px`,
    top: `${rect.top}px`,
    width: `${rect.width}px`,
    height: `${rect.height}px`,
  });
  element.append(image);
  layer.append(element);
  return element;
}

function opponentSlot(count, pile) {
  if (!count || !pile) return null;
  const width = Math.min(22, pile.rect.width / 3);
  const height = width * pile.rect.height / pile.rect.width;
  return {
    left: count.rect.left + (count.rect.width - width) / 2,
    top: count.rect.bottom + 5,
    width,
    height,
  };
}

const CardMotion = {
  mounted() {
    this.pending = [];
    this.queue = [];
    this.reduceMotion = window.matchMedia("(prefers-reduced-motion: reduce)");
    this.resetMotion = () => this.clear();
    window.addEventListener("resize", this.resetMotion);
    window.addEventListener("scroll", this.resetMotion, { passive: true });

    this.handleEvent("card-motion:before", (move) => this.capture(move));
    this.handleEvent("card-motion:after", () => this.enqueue());
  },

  updated() {
    this.maskCount();
    this.maskTableCards();
  },

  disconnected() {
    this.clear();
  },

  destroyed() {
    this.clear();
    window.removeEventListener("resize", this.resetMotion);
    window.removeEventListener("scroll", this.resetMotion);
  },

  capture(move) {
    const countSelector = move.player_id && `[data-card-count="${CSS.escape(move.player_id)}"]`;
    const groupSelector = move.action === "table"
      ? `[data-card-group][phx-value-player_id="${CSS.escape(move.table_id)}"][phx-value-position="${move.group_position}"]`
      : null;
    const positions = move.positions ?? (move.position == null ? [] : [move.position]);
    const find = (selector) => this.el.querySelector(selector);
    const hand = positions.length ? snapshot(find("[data-card-hand]")) : null;
    const removed = positions.map((position) => {
      const selector = `[data-card-slot="${CSS.escape(position)}"]`;
      hand?.image.querySelector(selector)?.style.setProperty("visibility", "hidden");
      return snapshot(find(`${selector} svg`));
    }).filter(Boolean);
    const previousCards = groupSelector ? cardKeys(groupCards(find(groupSelector))) : [];

    this.pending.push({
      ...move,
      pile: snapshot(find(discard)),
      stock: snapshot(find(stock)),
      countSelector,
      count: countSelector && snapshot(find(countSelector)),
      groupSelector,
      previousCards,
      removed,
      hand,
    });
  },

  enqueue() {
    const move = this.pending.shift();
    if (!move || this.reduceMotion.matches) return;

    const remote = Boolean(move.player_id);
    const drawing = move.action === "draw";
    const fromStock = move.source === "draw_pile";
    const landing = snapshot(this.el.querySelector(drawing && !remote ? newCard : discard));
    const pile = drawing && fromStock ? move.stock : move.pile;
    const opponent = opponentSlot(move.count, pile);
    const from = drawing ? pile?.rect : remote ? opponent : move.removed[0]?.rect;
    const to = drawing && remote ? opponent : landing?.rect;
    const face = drawing && remote ? pile?.image : landing?.image;
    const back = drawing && fromStock && !remote ? move.stock?.image : null;
    const cards = move.groupSelector
      ? this.tableFlights(move, opponent)
      : from?.width && to?.width && face ? [{ from, to, face, back }] : [];
    if (!cards.length) return;

    this.queue.push({
      cards,
      groupSelector: move.groupSelector,
      hand: move.hand,
      pile: drawing && !fromStock ? (remote ? landing : null) : move.pile,
      incoming: drawing && !remote,
      count: move.count,
      countSelector: move.countSelector,
    });
    this.playNext();
    this.maskNewCard();
    this.maskTableCards();
  },

  tableFlights(move, opponent) {
    const group = this.el.querySelector(move.groupSelector);
    const cards = groupCards(group);
    return cardKeys(cards).flatMap((key, index) => {
      if (move.previousCards.includes(key)) return [];
      const landing = snapshot(cards[index]);
      const source = move.removed.findIndex(({ image }) => image.innerHTML === landing.image.innerHTML);
      const from = source >= 0 ? move.removed.splice(source, 1)[0].rect : opponent;
      if (!from?.width || !landing.rect.width) return [];
      return [{ from, to: landing.rect, face: landing.image, key }];
    });
  },

  playNext() {
    if (this.active || !this.queue.length) return;
    const move = this.queue.shift();
    this.active = move;

    const layer = document.createElement("div");
    layer.className = "card-motion-layer";
    layer.setAttribute("aria-hidden", "true");
    layer.inert = true;
    document.body.append(layer);
    this.layer = layer;

    if (move.pile) {
      layer.dataset.hidePile = "";
      place(layer, move.pile);
    }
    if (move.hand) {
      layer.dataset.hideHand = "";
      place(layer, move.hand);
    }
    if (move.count) place(layer, move.count);
    this.maskCount();
    this.maskNewCard();

    const targets = move.groupSelector ? groupCards(this.el.querySelector(move.groupSelector)) : [];
    const keys = cardKeys(targets);
    this.flights = move.cards.map((card) => {
      const target = targets[keys.indexOf(card.key)];
      const to = target?.getBoundingClientRect() ?? card.to;
      return this.fly(layer, card, to);
    });

    const finish = () => {
      if (this.active !== move) return;
      this.active = null;
      this.flights = [];
      layer.remove();
      this.layer = null;
      this.maskCount();
      this.maskTableCards();
      this.playNext();
    };
    Promise.allSettled(this.flights.map((flight) => flight.finished)).then(finish);
  },

  fly(layer, { from, face, back }, to) {
    const card = place(layer, { rect: from, image: face });
    if (back) {
      const flip = document.createElement("div");
      flip.className = "card-motion-flip";
      flip.append(back, face);
      card.append(flip);
      flip.animate([{ transform: "rotateY(0deg)" }, { transform: "rotateY(180deg)" }], {
        duration: 190, delay: 35, easing: "ease-in-out", fill: "both",
      });
    }

    return card.animate([
      { transform: "translate(0, 0) scale(1)" },
      { transform: `translate(${to.left - from.left}px, ${to.top - from.top}px) scale(${to.width / from.width}, ${to.height / from.height})` },
    ], { duration: 340, easing: "cubic-bezier(.42, 0, .58, 1)", fill: "both" });
  },

  maskTableCards() {
    this.el.querySelectorAll("[data-card-placement-hidden]").forEach((card) => {
      card.removeAttribute("data-card-placement-hidden");
    });
    for (const move of [this.active, ...this.queue]) {
      if (!move?.groupSelector) continue;
      const cards = groupCards(this.el.querySelector(move.groupSelector));
      cardKeys(cards).forEach((key, index) => {
        if (move.cards.some((card) => card.key === key)) {
          cards[index].setAttribute("data-card-placement-hidden", "");
        }
      });
    }
  },

  maskNewCard() {
    this.layer?.toggleAttribute(
      "data-hide-new", this.active?.incoming || this.queue.some((move) => move.incoming),
    );
  },

  maskCount() {
    this.el.querySelector("[data-card-count-hidden]")?.removeAttribute("data-card-count-hidden");
    if (this.active?.countSelector) {
      this.el.querySelector(this.active.countSelector)?.setAttribute("data-card-count-hidden", "");
    }
  },

  clear() {
    this.pending = [];
    this.queue = [];
    this.active = null;
    this.flights?.forEach((flight) => flight.cancel());
    this.flights = [];
    this.layer?.remove();
    this.layer = null;
    this.maskCount();
    this.maskTableCards();
  },
};

export default CardMotion;
