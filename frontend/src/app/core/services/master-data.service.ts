import { Injectable } from '@angular/core';
import { HttpClient, HttpParams } from '@angular/common/http';
import { EMPTY, expand, filter } from 'rxjs';
import { environment } from '../../../environments/environment';
import {
  MasterKind,
  Client,
  ClientImportResult,
  ClientApiCall,
  Vehicle,
  GpsDevice,
  EventType,
  MasterForm,
  MasterRecord,
  DocumentLookup,
  LookupDocumentType,
} from '../../shared/models/master-data.model';

@Injectable({ providedIn: 'root' })
export class MasterDataService {
  private readonly base = `${environment.apiUrl}/master-data`;
  constructor(private http: HttpClient) {}
  list<T>(kind: MasterKind, filters: Record<string, string | number | boolean | undefined> = {}) {
    let params = new HttpParams();
    Object.entries(filters).forEach(([key, value]) => {
      if (value !== undefined) params = params.set(key, String(value));
    });
    return this.http.get<Record<string, T[]>>(`${this.base}/${kind}/`, { params });
  }
  clients(active = true) {
    return this.list<Client>('clients', { active });
  }
  clientApiHistory() {
    return this.http.get<{ calls: ClientApiCall[] }>(`${this.base}/clients/api-history`);
  }
  lookupDocument(kind: LookupDocumentType, number: string) {
    return this.http.get<DocumentLookup>(`${this.base}/clients/${kind.toLowerCase()}`, { params: { number } });
  }
  importCoolbox() {
    const url = `${this.base}/clients/import-coolbox`;
    type Batch = ClientImportResult | { batch_id: number; next_page: number };
    return this.http.post<Batch>(url, {}).pipe(
      expand(batch => 'next_page' in batch ? this.http.post<Batch>(`${url}/${batch.batch_id}`, {}) : EMPTY),
      filter((batch): batch is ClientImportResult => 'rejections' in batch),
    );
  }
  vehicles(clientId?: number, active = true) {
    return this.list<Vehicle>('vehicles', { client_id: clientId, active });
  }
  devices(vehicleId?: number, active = true) {
    return this.list<GpsDevice>('gps-devices', { vehicle_id: vehicleId, active });
  }
  eventTypes(active = true) {
    return this.list<EventType>('event-types', { active });
  }
  create(kind: MasterKind, data: MasterForm) {
    return this.http.post<{ message: string; record: MasterRecord }>(`${this.base}/${kind}/`, data);
  }
  update(kind: MasterKind, id: number, data: MasterForm) {
    return this.http.put<{ message: string; record: MasterRecord }>(
      `${this.base}/${kind}/${id}`,
      data,
    );
  }
  delete(kind: MasterKind, id: number) {
    return this.http.delete<{ message: string }>(`${this.base}/${kind}/${id}`);
  }
}
