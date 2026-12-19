// The Home Assistant Lists card ships from deploy/homeassistant/www, not this
// app, but jsdom here is the cheapest place to exercise it.
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
// @ts-expect-error plain JS module without types
import { buildDescription, parseDescription, sortItems } from '../../deploy/homeassistant/www/athan-list-card.js'

type Item = { uid: string; summary: string; status: string; description?: string; due?: string }

function mount(items: Item[], features = 1 | 2 | 4 | 16 | 64, config: object = { order: 'alpha' }, states: object = {}) {
  let push: (msg: { items: Item[] }) => void = () => {}
  const callService = vi.fn().mockResolvedValue(undefined)
  const sendMessagePromise = vi.fn().mockResolvedValue(null)
  const server = { items } // what Home Assistant would answer todo/item/list with
  const subscribeMessage = vi.fn((cb: typeof push) => { push = cb; return Promise.resolve(() => {}) })
  const hass = {
    states: {
      'todo.to_do': { entity_id: 'todo.to_do', attributes: { supported_features: features } },
      'person.judy': { entity_id: 'person.judy', attributes: { friendly_name: 'Judy' } },
      'person.osama': { entity_id: 'person.osama', attributes: { friendly_name: 'Osama' } },
      ...states,
    },
    callService,
    callWS: vi.fn(() => Promise.resolve({ items: server.items })),
    connection: { connected: true, subscribeMessage, sendMessagePromise },
  }
  const card = document.createElement('athan-list-card') as HTMLElement & {
    setConfig(c: object): void; hass: object
  }
  card.setConfig({ entity: 'todo.to_do', title: 'To-do', count: '{n} open', ...config })
  document.body.appendChild(card)
  card.hass = hass
  push({ items })
  const root = card.shadowRoot!
  const click = (sel: string) => (root.querySelector(sel) as HTMLElement).click()
  return { card, root, click, callService, sendMessagePromise, subscribeMessage, hass, server, push: (m: { items: Item[] }) => push(m) }
}

// No description support, so one ungrouped list, like the Shopping list.
const shop: Item[] = [
  { uid: 'm', summary: 'Milk', status: 'needs_action' },
  { uid: 'e', summary: 'Eggs', status: 'needs_action' },
  { uid: 'b', summary: 'Bread', status: 'needs_action' },
  { uid: 'x', summary: 'Apples', status: 'completed' },
]
const rows = (root: ShadowRoot) => [...root.querySelectorAll('.item')].map((li) => (li as HTMLElement).dataset.uid)

// Rows are 50px tall; jsdom has no layout of its own.
function drag(root: ShadowRoot, uid: string, dy: number) {
  const grip = root.querySelector(`.item[data-uid="${uid}"] .grip`)!
  grip.dispatchEvent(new MouseEvent('pointerdown', { bubbles: true, clientY: 100 }))
  window.dispatchEvent(new MouseEvent('pointermove', { clientY: 100 + dy }))
  window.dispatchEvent(new MouseEvent('pointerup', { clientY: 100 + dy }))
}

const items: Item[] = [
  { uid: 'a', summary: 'Bins out', status: 'needs_action', description: '@Judy\nGreen one' },
  { uid: 'b', summary: 'Call the plumber', status: 'needs_action', description: '@Osama' },
  { uid: 'c', summary: 'Buy stamps', status: 'needs_action' },
  { uid: 'd', summary: 'Fix shelf', status: 'completed' },
]

describe('athan-list-card', () => {
  beforeEach(async () => {
    vi.useFakeTimers()
    localStorage.clear()
    // @ts-expect-error plain JS module without types
    await import('../../deploy/homeassistant/www/athan-list-card.js')
  })
  afterEach(() => { document.body.innerHTML = ''; vi.useRealTimers() })

  it('keeps the assignee in the description', () => {
    expect(parseDescription('@Judy\nGreen one')).toEqual({ who: 'Judy', notes: 'Green one' })
    expect(parseDescription('just notes')).toEqual({ who: null, notes: 'just notes' })
    expect(buildDescription('Judy', 'Green one')).toBe('@Judy\nGreen one')
    expect(buildDescription('Osama', '')).toBe('@Osama')
    expect(buildDescription(null, '  ')).toBeNull()
  })

  it('groups open items by person and counts them', () => {
    const { root } = mount(items)
    const heads = [...root.querySelectorAll('.group-head .toggle span:not(.avatar):not(.n)')].map((e) => e.textContent)
    expect(heads).toEqual(['Judy', 'Osama', 'Anyone', 'Done'])
    expect(root.querySelector('.count')!.textContent).toBe('3 open')
  })

  it('collapses a group and remembers it', () => {
    const { root, click } = mount(items)
    click('[data-group="p:Judy"]')
    expect(root.querySelector('.group')!.classList.contains('collapsed')).toBe(true)
    expect(JSON.parse(localStorage.getItem('athan-list:todo.to_do')!).groups['p:Judy']).toBe(true)
  })

  it('collapses the whole list from its header', () => {
    const { root } = mount(items)
    ;(root.querySelector('.head') as HTMLElement).click()
    expect(root.querySelector('ha-card')!.classList.contains('collapsed')).toBe(true)
  })

  it('deletes everything selected after the undo window', () => {
    const { root, click, callService } = mount(items)
    click('.select')
    click('[data-all]')
    expect(root.querySelector('.bar .grow')!.textContent).toBe('4 selected')
    click('[data-delete-selected]')
    expect(root.querySelectorAll('.item')).toHaveLength(0)
    expect(callService).not.toHaveBeenCalled()
    vi.advanceTimersByTime(6000)
    expect(callService).toHaveBeenCalledWith('todo', 'remove_item', { item: ['a', 'b', 'c', 'd'] }, { entity_id: 'todo.to_do' })
  })

  it('undo brings deleted items back without telling Home Assistant', () => {
    const { root, click, callService } = mount(items)
    click('.select')
    click('.item[data-uid="c"] .check')
    click('[data-delete-selected]')
    click('[data-undo]')
    vi.advanceTimersByTime(10000)
    expect(callService).not.toHaveBeenCalled()
    expect(root.querySelector('.item[data-uid="c"]')).not.toBeNull()
  })

  it('swipe left deletes one item', () => {
    const { root, callService } = mount(items)
    const slide = root.querySelector('.item[data-uid="c"] .summary')!
    slide.dispatchEvent(new MouseEvent('pointerdown', { bubbles: true, clientX: 300, clientY: 10 }))
    window.dispatchEvent(new MouseEvent('pointermove', { clientX: 200, clientY: 12 }))
    window.dispatchEvent(new MouseEvent('pointerup', { clientX: 120, clientY: 12 }))
    vi.advanceTimersByTime(200)
    expect(root.querySelector('.item[data-uid="c"]')).toBeNull()
    vi.advanceTimersByTime(6000)
    expect(callService).toHaveBeenCalledWith('todo', 'remove_item', { item: ['c'] }, { entity_id: 'todo.to_do' })
  })

  it('a vertical drag scrolls instead of deleting', () => {
    const { root } = mount(items)
    const slide = root.querySelector('.item[data-uid="c"] .summary')!
    slide.dispatchEvent(new MouseEvent('pointerdown', { bubbles: true, clientX: 300, clientY: 10 }))
    window.dispatchEvent(new MouseEvent('pointermove', { clientX: 290, clientY: 60 }))
    window.dispatchEvent(new MouseEvent('pointerup', { clientX: 100, clientY: 80 }))
    vi.advanceTimersByTime(7000)
    expect(root.querySelector('.item[data-uid="c"]')).not.toBeNull()
  })

  it('reassigns an item from its editor', () => {
    const { root, click, callService } = mount(items)
    click('.item[data-uid="c"] .text')
    click('.editor .chip[data-who="Judy"]')
    ;(root.querySelector('.editor textarea') as HTMLTextAreaElement).value = 'First class'
    click('.editor [type="submit"]')
    expect(callService).toHaveBeenCalledWith('todo', 'update_item',
      { item: 'c', rename: 'Buy stamps', due_date: null, description: '@Judy\nFirst class' },
      { entity_id: 'todo.to_do' })
  })

  it('adds an item for the chosen person', () => {
    const { root, callService } = mount(items)
    ;(root.querySelector('.add .chip[data-who="Osama"]') as HTMLElement).click()
    const input = root.querySelector('.add input') as HTMLInputElement
    input.value = 'Renew passport'
    input.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter' }))
    expect(callService).toHaveBeenCalledWith('todo', 'add_item',
      { item: 'Renew passport', description: '@Osama' }, { entity_id: 'todo.to_do' })
  })

  it('keeps a saved order, with new items at the end', () => {
    expect(sortItems(shop, undefined, ['b', 'x', 'm']).map((i: Item) => i.uid)).toEqual(['b', 'x', 'm', 'e'])
    expect(sortItems(shop, 'alpha', ['b', 'x', 'm']).map((i: Item) => i.uid)).toEqual(['x', 'b', 'e', 'm'])
  })

  it("shows Home Assistant's order, not alphabetical, by default", () => {
    const { root } = mount(shop, 1 | 2 | 4 | 8, {})
    expect(rows(root)).toEqual(['m', 'e', 'b', 'x'])
  })

  describe('drag to reorder', () => {
    beforeEach(() => { Object.defineProperty(HTMLElement.prototype, 'offsetHeight', { configurable: true, get: () => 50 }) })
    afterEach(() => { delete (HTMLElement.prototype as { offsetHeight?: number }).offsetHeight })

    it('moves an item and Home Assistant keeps the new order', () => {
      const { root, sendMessagePromise } = mount(shop, 1 | 2 | 4 | 8, {})
      drag(root, 'm', 60)
      expect(rows(root)).toEqual(['e', 'm', 'b', 'x'])
      expect(sendMessagePromise).toHaveBeenLastCalledWith({ type: 'todo/item/move', entity_id: 'todo.to_do', uid: 'm', previous_uid: 'e' })
      drag(root, 'b', -110)
      expect(rows(root)).toEqual(['b', 'e', 'm', 'x'])
      expect(sendMessagePromise).toHaveBeenLastCalledWith({ type: 'todo/item/move', entity_id: 'todo.to_do', uid: 'b' })
    })

    it('a drag that ends where it began saves nothing', () => {
      const { root, sendMessagePromise } = mount(shop, 1 | 2 | 4 | 8, {})
      drag(root, 'e', 20)
      expect(rows(root)).toEqual(['m', 'e', 'b', 'x'])
      expect(sendMessagePromise).not.toHaveBeenCalled()
    })

    it("saves the order of a list Home Assistant can't reorder, like Alexa's", () => {
      const saved = { 'sensor.athan_list_order': { entity_id: 'sensor.athan_list_order', attributes: { lists: { 'todo.to_do': ['b', 'e', 'm'] } } } }
      const { root, callService } = mount(shop, 1 | 2 | 4, {}, saved)
      expect(rows(root)).toEqual(['b', 'e', 'm', 'x'])
      drag(root, 'b', 60)
      expect(rows(root)).toEqual(['e', 'b', 'm', 'x'])
      expect(callService).toHaveBeenCalledWith('script', 'athan_list_order', { entity: 'todo.to_do', order: ['e', 'b', 'm', 'x'] })
    })

    it('offers no handle where an order cannot be kept', () => {
      expect(mount(shop, 1 | 2 | 4, {}).root.querySelector('.grip')).toBeNull()
      document.body.innerHTML = ''
      expect(mount(shop, 1 | 2 | 4 | 8).root.querySelector('.grip')).toBeNull()
      document.body.innerHTML = ''
      const { root } = mount(shop, 1 | 2 | 4 | 8, {})
      expect(root.querySelectorAll('.grip')).toHaveLength(3)
      expect(root.querySelector('.item[data-uid="x"] .grip')).toBeNull()
    })
  })

  it("shows its own change even when live updates have stopped, and logs that they had", async () => {
    const { root, click, callService, server } = mount(shop, 1 | 2 | 4 | 8, {})
    server.items = shop.map((i) => (i.uid === 'e' ? { ...i, status: 'completed' } : i))
    click('.item[data-uid="e"] .check')
    await vi.advanceTimersByTimeAsync(0)
    expect(root.querySelector('.item[data-uid="e"]')!.classList.contains('done')).toBe(true)
    expect(callService).toHaveBeenCalledWith('system_log', 'write', expect.objectContaining({ level: 'warning' }))
  })

  it('waits for Home Assistant to be reachable before listening for changes', () => {
    const { card, hass, subscribeMessage } = mount(shop, 1 | 2 | 4 | 8, {})
    expect(subscribeMessage).toHaveBeenCalledTimes(1)
    document.body.innerHTML = ''
    hass.connection.connected = false
    const again = document.createElement('athan-list-card') as typeof card
    again.setConfig({ entity: 'todo.to_do' })
    document.body.appendChild(again)
    again.hass = hass
    expect(subscribeMessage).toHaveBeenCalledTimes(1) // a subscription sent now would never start
    hass.connection.connected = true
    again.hass = { ...hass }
    expect(subscribeMessage).toHaveBeenCalledTimes(2)
  })

  it('lists without descriptions are not assignable', () => {
    const { root } = mount(items, 1 | 2 | 4 | 8)
    expect(root.querySelector('.who')).toBeNull()
    const heads = [...root.querySelectorAll('.group-head .toggle span:not(.n)')].map((e) => e.textContent)
    expect(heads).toEqual(['Done'])
  })
})
